package com.ledgerline.payments.application;

import com.ledgerline.ledger.application.DatabaseRejections;
import com.ledgerline.ledger.application.PaymentLedger;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.payments.application.PaymentSteps.Send;
import com.ledgerline.payments.domain.Attempt;
import com.ledgerline.payments.domain.AttemptId;
import com.ledgerline.payments.domain.AttemptKind;
import com.ledgerline.payments.domain.AttemptOutcome;
import com.ledgerline.payments.domain.CallbackRules;
import com.ledgerline.payments.domain.Merchant;
import com.ledgerline.payments.domain.Payment;
import com.ledgerline.payments.domain.PaymentErrorCode;
import com.ledgerline.payments.domain.PaymentException;
import com.ledgerline.payments.domain.PaymentId;
import com.ledgerline.payments.domain.PaymentMethod;
import com.ledgerline.payments.domain.PaymentOperation;
import com.ledgerline.payments.domain.PaymentRules;
import com.ledgerline.payments.domain.PaymentStatus;
import com.ledgerline.payments.domain.Processor;
import com.ledgerline.payments.domain.ProcessorCallback;
import com.ledgerline.payments.domain.ProcessorResult;
import com.ledgerline.payments.domain.Refund;
import com.ledgerline.payments.domain.RefundId;
import com.ledgerline.payments.domain.RefundStatus;
import com.ledgerline.payments.persistence.PaymentIdempotencyRepository;
import com.ledgerline.payments.persistence.PaymentIdempotencyRepository.BoundKey;
import com.ledgerline.payments.persistence.PaymentPartyRepository;
import com.ledgerline.payments.persistence.PaymentRepository;
import com.ledgerline.payments.persistence.PaymentSqlErrors;
import com.ledgerline.payments.persistence.RefundRepository;
import com.ledgerline.shared.money.Money;
import java.security.MessageDigest;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.Comparator;
import java.util.List;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.concurrent.ThreadLocalRandom;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * The database transactions of refunds, following the payment execution protocol: transaction A
 * locks the payment, checks the refund against what is left of the captured amount, records the
 * refund as PROCESSING and, for a card payment, a PENDING refund attempt; the processor is called
 * with no transaction open; transaction B records the answer and, on a confirmed refund only, posts
 * the REFUND transaction and moves the payment to its refund-derived status. A wallet refund needs
 * no processor and completes in transaction A.
 *
 * <p>Every change to a payment's refunds happens under the payment's row lock, so concurrent
 * refunds of one payment are checked one after another against the amounts the others reserved.
 */
@Service
public class RefundSteps {

  static final String REFUND_LIMIT_SQLSTATE = "LL111";
  static final String REFUND_LIMIT_CONSTRAINT = "payment_refunds_consistent_with_payment";

  /** The result of starting a refund: the refund, and the request to send if there is one. */
  public record Started(RefundId refundId, boolean replayed, Optional<Send> send) {}

  private final PaymentRepository payments;
  private final RefundRepository refunds;
  private final PaymentPartyRepository parties;
  private final PaymentIdempotencyRepository keys;
  private final PaymentLedger ledger;
  private final ProcessorClient processors;
  private final PaymentSettings settings;
  private final PaymentMetrics metrics;
  private final DatabaseRejections rejections;
  private final Clock clock;
  private final PaymentTimeline timeline;

  RefundSteps(
      PaymentRepository payments,
      RefundRepository refunds,
      PaymentPartyRepository parties,
      PaymentIdempotencyRepository keys,
      PaymentLedger ledger,
      ProcessorClient processors,
      PaymentSettings settings,
      PaymentMetrics metrics,
      DatabaseRejections rejections,
      Clock clock,
      PaymentTimeline timeline) {
    this.timeline = timeline;
    this.payments = payments;
    this.refunds = refunds;
    this.parties = parties;
    this.keys = keys;
    this.ledger = ledger;
    this.processors = processors;
    this.settings = settings;
    this.metrics = metrics;
    this.rejections = rejections;
    this.clock = clock;
  }

  /**
   * Transaction A of a refund: claims the key, locks the payment, checks the amount against the
   * captured amount less every refund that has not failed, and records the refund. A wallet refund
   * is posted here; a card refund returns its attempt to be sent.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Started start(
      PaymentRequest request, PaymentId paymentId, long amountMinor, String reason) {
    keys.setLockTimeout(settings.idempotencyLockTimeout());
    RefundId id = RefundId.random();
    if (!keys.claim(
        request.principal(),
        request.key(),
        PaymentOperationType.REFUND_PAYMENT.name(),
        paymentId,
        id,
        request.fingerprint())) {
      BoundKey bound =
          keys.find(request.principal(), request.key())
              .orElseThrow(() ->
                  new IllegalStateException("idempotency key " + request.key() + " vanished"));
      if (!bound.operation().equals(PaymentOperationType.REFUND_PAYMENT.name())
          || !MessageDigest.isEqual(bound.fingerprint(), request.fingerprint())) {
        throw new PaymentException(
            PaymentErrorCode.IDEMPOTENCY_KEY_REUSED,
            "idempotency key " + request.key() + " was used for a different request");
      }
      return new Started(bound.refundId().orElseThrow(), true, Optional.empty());
    }
    Payment payment = lock(paymentId);
    PaymentRules.requireRefundable(payment, amountMinor, refunds.forPayment(paymentId));
    Instant now = now();
    Refund refund =
        new Refund(
            id,
            paymentId,
            payment.ledgerId(),
            amountMinor,
            reason,
            RefundStatus.PROCESSING,
            Optional.empty(),
            Optional.empty(),
            request.principal(),
            now,
            Optional.empty());
    refunds.insert(refund);
    backstop(payments::checkRefundsNow);
    if (payment.method() == PaymentMethod.WALLET) {
      succeed(
          payment,
          refund,
          null,
          request.principal(),
          payment.walletAccountId().orElseThrow(),
          "WALLET_REFUND_SUCCEEDED");
      return new Started(id, false, Optional.empty());
    }
    Processor processor = processorOf(payment);
    List<Attempt> attempts = payments.attempts(paymentId);
    Attempt attempt =
        new Attempt(
            AttemptId.random(),
            paymentId,
            processor.id(),
            PaymentOperation.REFUND,
            AttemptKind.SEND,
            PaymentRules.refundKey(paymentId, id),
            nextAttemptNo(attempts),
            Optional.of(amountMinor),
            now,
            Optional.empty(),
            AttemptOutcome.PENDING,
            Optional.empty(),
            Optional.empty(),
            Optional.empty(),
            Optional.of(id));
    payments.insertAttempt(attempt);
    timeline.recordRefund(
        payment,
        payment.status(),
        payment.status(),
        refund,
        "REFUND_SENT",
        attempt.id(),
        request.principal());
    metrics.refund(payment.method(), RefundStatus.PROCESSING);
    checkConstraints();
    return new Started(id, false, Optional.of(new Send(payment, attempt, processor)));
  }

  /**
   * Transaction B of a card refund: records the processor's answer. Only a confirmed refund posts;
   * a definite rejection releases the reserved amount; an unknown answer keeps it reserved until
   * the refund is resolved with the same processor.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Refund complete(AttemptId attemptId, ProcessorResult result, PrincipalId principal) {
    if (result.outcome() == AttemptOutcome.NOT_FOUND) {
      throw new IllegalArgumentException("only an inquiry can find no record");
    }
    Attempt unlocked = attempt(attemptId);
    Payment payment = lock(unlocked.paymentId());
    Attempt attempt = attempt(attemptId);
    Refund refund = refundOf(attempt);
    if (attempt.outcome() != AttemptOutcome.PENDING) {
      return refund;
    }
    payments.completeAttempt(attemptId, result, now());
    return apply(payment, refund, attempt, result, principal, "REFUND_" + result.outcome());
  }

  /**
   * Applies a processor callback about the refund request {@code sent}, inside the caller's
   * transaction (after the inbox row, then the payment row, per the lock order). A refund still
   * processing or unknown is resolved through the same logic as a processor answer, its pending
   * requests completed with the callback's outcome; a refund already settled is only compared with
   * the callback, never changed.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public CallbackRules.Verdict applyEvidence(
      Attempt sent, ProcessorCallback callback, PrincipalId principal) {
    Payment payment = lock(sent.paymentId());
    Refund refund = refundOf(sent);
    CallbackRules.Verdict verdict =
        CallbackRules.verdict(
            !refund.status().terminal(),
            CallbackRules.recorded(refund.status()),
            callback,
            OptionalLong.of(refund.amountMinor()));
    if (verdict != CallbackRules.Verdict.APPLY) {
      return verdict;
    }
    Instant now = now();
    for (Attempt pending : ownAttempts(payments.attempts(payment.id()), refund.id())) {
      if (pending.outcome() == AttemptOutcome.PENDING) {
        payments.completeAttempt(pending.id(), callback.asResult(), now);
      }
    }
    apply(
        payment,
        refund,
        sent,
        callback.asResult(),
        principal,
        "CALLBACK_REFUND_" + callback.outcome());
    metrics.resolution("CALLBACK");
    return verdict;
  }

  /**
   * Starts resolving a refund of unknown outcome with an inquiry to the payment's own processor
   * under the refund's key. Empty if the refund is no longer unknown, a request for it is still
   * pending, or the processor's inquiry breaker is open (the refund is then retried later).
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Optional<Send> startResolution(RefundId id) {
    Refund unlocked = find(id);
    Payment payment = lock(unlocked.paymentId());
    Refund refund = find(id);
    if (refund.status() != RefundStatus.UNKNOWN) {
      return Optional.empty();
    }
    List<Attempt> attempts = payments.attempts(payment.id());
    List<Attempt> own = ownAttempts(attempts, id);
    if (own.stream().anyMatch(a -> a.outcome() == AttemptOutcome.PENDING)) {
      return Optional.empty();
    }
    Processor processor = processorOf(payment);
    if (!processors.acceptingInquiries(processor)) {
      refunds.update(refund.withNextResolutionAt(retryAt(own)));
      metrics.resolution("DEFERRED");
      return Optional.empty();
    }
    Attempt inquiry = follow(payment, lastSent(own), AttemptKind.INQUIRY, attempts);
    payments.insertAttempt(inquiry);
    refunds.update(refund.withNextResolutionAt(now().plus(settings.resolutionLease())));
    return Optional.of(new Send(payment, inquiry, processor));
  }

  /**
   * Records an inquiry's answer about a refund. A recorded result resolves the refund. No record:
   * within the settle window, wait; after it, re-send the refund under the same key, returned here
   * to be sent. An inconclusive inquiry schedules another.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Optional<Send> completeInquiry(
      AttemptId attemptId, ProcessorResult result, PrincipalId principal) {
    Attempt unlocked = attempt(attemptId);
    Payment payment = lock(unlocked.paymentId());
    Attempt inquiry = attempt(attemptId);
    Refund refund = refundOf(inquiry);
    if (inquiry.outcome() != AttemptOutcome.PENDING) {
      return Optional.empty();
    }
    payments.completeAttempt(attemptId, result, now());
    if (refund.status() != RefundStatus.UNKNOWN) {
      return Optional.empty();
    }
    List<Attempt> attempts = payments.attempts(payment.id());
    List<Attempt> own = ownAttempts(attempts, refund.id());
    switch (result.outcome()) {
      case SUCCEEDED, DECLINED, FAILED_DEFINITE -> {
        apply(payment, refund, inquiry, result, principal, "INQUIRY_REFUND_" + result.outcome());
        metrics.resolution("RESOLVED");
        return Optional.empty();
      }
      case NOT_FOUND -> {
        Attempt sent = lastSent(own);
        switch (PaymentRules.afterNoRecord(
            PaymentOperation.REFUND, sent.sentAt(), now(), settings.settleWindow())) {
          case WAIT -> {
            refunds.update(refund.withNextResolutionAt(retryAt(own)));
            metrics.resolution("WAITING");
            return Optional.empty();
          }
          case RETRY_SAME_KEY -> {
            Attempt resend = follow(payment, sent, AttemptKind.SEND, attempts);
            payments.insertAttempt(resend);
            refunds.update(refund.withNextResolutionAt(now().plus(settings.resolutionLease())));
            metrics.resolution("RESENT");
            return Optional.of(new Send(payment, resend, processorOf(payment)));
          }
          default -> throw new IllegalStateException("a refund is never failed for no record");
        }
      }
      default -> {
        refunds.update(refund.withNextResolutionAt(retryAt(own)));
        metrics.resolution("INCONCLUSIVE");
        return Optional.empty();
      }
    }
  }

  /** Leases up to {@code limit} unknown refunds due for resolution. */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public List<RefundId> leaseDue(int limit) {
    Instant now = now();
    return refunds.leaseUnknown(now, now.plus(settings.resolutionLease()), limit);
  }

  private Refund apply(
      Payment payment,
      Refund refund,
      Attempt attempt,
      ProcessorResult result,
      PrincipalId principal,
      String cause) {
    if (refund.status().terminal()) {
      return refund;
    }
    RefundStatus next = PaymentRules.refundAfter(result.outcome());
    return switch (next) {
      case SUCCEEDED ->
          succeed(
              payment,
              refund,
              attempt.id(),
              principal,
              processorOf(payment).receivableAccountId(),
              cause);
      case FAILED -> {
        Refund failed = refund.withStatus(RefundStatus.FAILED, now());
        refunds.update(failed);
        timeline.recordRefund(
            payment, payment.status(), payment.status(), failed, cause, attempt.id(), principal);
        metrics.refund(payment.method(), RefundStatus.FAILED);
        yield failed;
      }
      case UNKNOWN -> {
        List<Attempt> own = ownAttempts(payments.attempts(payment.id()), refund.id());
        Refund unknown =
            (refund.status() == RefundStatus.UNKNOWN
                    ? refund
                    : refund.withStatus(RefundStatus.UNKNOWN, now()))
                .withNextResolutionAt(retryAt(own));
        refunds.update(unknown);
        if (refund.status() != RefundStatus.UNKNOWN) {
          timeline.recordRefund(
              payment, payment.status(), payment.status(), unknown, cause, attempt.id(), principal);
          metrics.refund(payment.method(), RefundStatus.UNKNOWN);
        }
        yield unknown;
      }
      default -> throw new IllegalStateException(result.outcome() + " cannot lead to " + next);
    };
  }

  /**
   * Posts a confirmed refund: a debit of the merchant payable and a credit of {@code credited}, in
   * the payment's currency, then moves the payment to the status its refunded total implies.
   */
  private Refund succeed(
      Payment payment,
      Refund refund,
      AttemptId attempt,
      PrincipalId principal,
      AccountId credited,
      String cause) {
    Merchant merchant = parties.findMerchant(payment.merchantId()).orElseThrow();
    TransactionId transaction =
        ledger.postRefund(
            principal,
            payment.ledgerId(),
            merchant.payableAccountId(),
            credited,
            Money.of(refund.amountMinor(), payment.currency()),
            "Refund " + refund.id() + " of payment " + payment.id(),
            payment.externalReference().orElse(null));
    Refund done = refund.succeeded(transaction, now());
    refunds.update(done);
    PaymentStatus next =
        PaymentRules.statusAfterRefunds(
            payment.capturedAmountMinor().orElseThrow(),
            PaymentRules.refunded(refunds.forPayment(payment.id())));
    Payment saved = next == payment.status() ? payment : payments.update(payment.withStatus(next));
    timeline.recordRefund(saved, payment.status(), next, done, cause, attempt, principal);
    if (next != payment.status()) {
      metrics.status(saved.method(), next);
    }
    metrics.refund(payment.method(), RefundStatus.SUCCEEDED);
    checkConstraints();
    return done;
  }

  /**
   * Runs the payment checks now rather than at commit. A refund total over the captured amount
   * reaching the database means the application's own check let it through: it is counted as a
   * backstop rejection and reported as the domain error.
   */
  private void checkConstraints() {
    backstop(payments::checkConstraints);
  }

  private void backstop(Runnable check) {
    try {
      check.run();
    } catch (RuntimeException e) {
      if (PaymentSqlErrors.sqlState(e).filter(REFUND_LIMIT_SQLSTATE::equals).isPresent()) {
        rejections.recordBackstop(
            REFUND_LIMIT_CONSTRAINT,
            REFUND_LIMIT_SQLSTATE,
            PaymentErrorCode.REFUND_EXCEEDS_CAPTURED.name());
        throw new PaymentException(
            PaymentErrorCode.REFUND_EXCEEDS_CAPTURED,
            "refunds would exceed the captured amount of the payment");
      }
      throw e;
    }
  }

  private Instant retryAt(List<Attempt> own) {
    int inquiries = (int) own.stream().filter(a -> a.kind() == AttemptKind.INQUIRY).count();
    return now()
        .plus(
            PaymentRules.backoff(
                settings.resolutionDelay(),
                settings.resolutionMaxDelay(),
                inquiries,
                ThreadLocalRandom.current().nextDouble()));
  }

  private Attempt follow(
      Payment payment, Attempt original, AttemptKind kind, List<Attempt> attempts) {
    return new Attempt(
        AttemptId.random(),
        payment.id(),
        original.processorId(),
        PaymentOperation.REFUND,
        kind,
        original.processorKey(),
        nextAttemptNo(attempts),
        original.amountMinor(),
        now(),
        Optional.empty(),
        AttemptOutcome.PENDING,
        Optional.empty(),
        Optional.empty(),
        Optional.empty(),
        original.refundId());
  }

  private static List<Attempt> ownAttempts(List<Attempt> attempts, RefundId refund) {
    return attempts.stream().filter(a -> a.refundId().filter(refund::equals).isPresent()).toList();
  }

  private static Attempt lastSent(List<Attempt> own) {
    return own.stream()
        .filter(a -> a.kind() == AttemptKind.SEND)
        .max(Comparator.comparingInt(Attempt::attemptNo))
        .orElseThrow(() -> new IllegalStateException("no refund request was sent"));
  }

  private static int nextAttemptNo(List<Attempt> attempts) {
    return attempts.stream().mapToInt(Attempt::attemptNo).max().orElse(0) + 1;
  }

  private Refund refundOf(Attempt attempt) {
    return find(
        attempt
            .refundId()
            .orElseThrow(() -> new IllegalArgumentException(attempt.id() + " is not a refund")));
  }

  private Refund find(RefundId id) {
    return refunds
        .find(id)
        .orElseThrow(() ->
            new PaymentException(
                PaymentErrorCode.REFUND_NOT_FOUND, "refund " + id + " does not exist"));
  }

  private Payment lock(PaymentId id) {
    return payments
        .lockForUpdate(id)
        .orElseThrow(() ->
            new PaymentException(
                PaymentErrorCode.PAYMENT_NOT_FOUND, "payment " + id + " does not exist"));
  }

  private Attempt attempt(AttemptId id) {
    return payments
        .findAttempt(id)
        .orElseThrow(() -> new IllegalStateException("attempt " + id + " does not exist"));
  }

  private Processor processorOf(Payment payment) {
    return parties.findProcessor(payment.processorId().orElseThrow()).orElseThrow();
  }

  private Instant now() {
    return clock.instant().truncatedTo(ChronoUnit.MICROS);
  }
}
