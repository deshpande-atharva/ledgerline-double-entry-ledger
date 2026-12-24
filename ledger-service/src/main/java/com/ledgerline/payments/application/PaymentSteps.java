package com.ledgerline.payments.application;

import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.ledger.application.PaymentLedger;
import com.ledgerline.ledger.application.PaymentLedger.WalletCapture;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AuthorizeHoldCommand;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.payments.domain.Attempt;
import com.ledgerline.payments.domain.AttemptId;
import com.ledgerline.payments.domain.AttemptKind;
import com.ledgerline.payments.domain.AttemptOutcome;
import com.ledgerline.payments.domain.CallbackRules;
import com.ledgerline.payments.domain.Fees;
import com.ledgerline.payments.domain.FenceState;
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
import com.ledgerline.payments.domain.RefundStatus;
import com.ledgerline.payments.persistence.PaymentIdempotencyRepository;
import com.ledgerline.payments.persistence.PaymentIdempotencyRepository.BoundKey;
import com.ledgerline.payments.persistence.PaymentPartyRepository;
import com.ledgerline.payments.persistence.PaymentRepository;
import com.ledgerline.payments.persistence.PaymentRepository.Interrupted;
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
import java.util.regex.Pattern;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.TransactionDefinition;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * The database transactions of the payment execution protocol. Each public method is one
 * transaction at READ COMMITTED; none is ever open while a processor is called.
 *
 * <p>Starting an operation (transaction A) locks the payment row, checks the transition, moves the
 * payment to the operation's in-flight state and records a PENDING attempt carrying the operation's
 * deterministic processor key. Completing it (transaction B) locks the payment again, completes the
 * attempt, applies the transition and, for a confirmed capture, posts the ledger effect in the same
 * transaction. Locks follow the global order: idempotency key, payment row, then whatever the
 * ledger takes (period, hold row, balance rows ascending).
 */
@Service
public class PaymentSteps {

  private static final Logger log = LoggerFactory.getLogger(PaymentSteps.class);

  /** The outcome of starting an operation. */
  public sealed interface Start permits Replay, Send, Done {}

  /** The idempotency key is already bound to this payment by an earlier identical request. */
  public record Replay(PaymentId paymentId) implements Start {}

  /** Transaction A committed: the attempt must now be sent to the processor. */
  public record Send(Payment payment, Attempt attempt, Processor processor) implements Start {}

  /** The operation finished inside the transaction (wallet payments, no processor available). */
  public record Done(Payment payment) implements Start {}

  /** What a callback did to its payment, and the payment afterwards. */
  public record Evidence(CallbackRules.Verdict verdict, Payment payment) {}

  static final String NO_PROCESSOR_AVAILABLE = "NO_PROCESSOR_AVAILABLE";
  static final String PROCESSOR_NO_RECORD = "PROCESSOR_NO_RECORD";
  static final String INSUFFICIENT_FUNDS = "INSUFFICIENT_FUNDS";

  private static final Pattern CARD_TOKEN = Pattern.compile("tok_[A-Za-z0-9_]{1,124}");
  private static final Pattern DIGIT_RUN = Pattern.compile("[0-9]{12,}");

  private final PaymentRepository payments;
  private final RefundRepository refunds;
  private final PaymentPartyRepository parties;
  private final PaymentIdempotencyRepository keys;
  private final PaymentLedger ledger;
  private final ProcessorClient processors;
  private final PaymentSettings settings;
  private final PaymentMetrics metrics;
  private final Clock clock;
  private final TransactionTemplate savepoint;
  private final PaymentTimeline timeline;

  PaymentSteps(
      PaymentRepository payments,
      RefundRepository refunds,
      PaymentPartyRepository parties,
      PaymentIdempotencyRepository keys,
      PaymentLedger ledger,
      ProcessorClient processors,
      PaymentSettings settings,
      PaymentMetrics metrics,
      Clock clock,
      PlatformTransactionManager transactionManager,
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
    this.clock = clock;
    this.savepoint = new TransactionTemplate(transactionManager);
    this.savepoint.setPropagationBehavior(TransactionDefinition.PROPAGATION_NESTED);
  }

  /**
   * Claims the key and records a new payment. A CARD payment is routed to the highest-priority
   * processor that is accepting requests and its authorization is started; with none available it
   * fails without any processor or ledger effect. A WALLET payment is authorized here, as a hold on
   * the wallet, or declined if the wallet cannot cover it.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Start startCreate(PaymentRequest request, CreatePaymentCommand command) {
    keys.setLockTimeout(settings.idempotencyLockTimeout());
    Merchant merchant =
        parties
            .findMerchant(command.merchantId())
            .orElseThrow(() ->
                new PaymentException(
                    PaymentErrorCode.MERCHANT_NOT_FOUND,
                    "merchant " + command.merchantId() + " does not exist"));
    PaymentId id = PaymentId.random();
    Optional<PaymentId> replay = claim(request, PaymentOperationType.CREATE_PAYMENT, id);
    if (replay.isPresent()) {
      return new Replay(replay.get());
    }
    validate(merchant, command);
    Instant now = now();
    Payment created =
        Payment.builder()
            .id(id)
            .ledgerId(merchant.ledgerId())
            .merchantId(merchant.id())
            .method(command.method())
            .amountMinor(command.amount().amountMinor())
            .currency(command.amount().currency())
            .captureMode(command.captureMode())
            .cardToken(Optional.ofNullable(command.cardToken()))
            .walletAccountId(Optional.ofNullable(command.walletAccountId()))
            .status(PaymentStatus.CREATED)
            .feeBps(merchant.feeBps())
            .feeFixedMinor(merchant.feeFixedMinor())
            .description(Optional.ofNullable(command.description()))
            .externalReference(Optional.ofNullable(command.externalReference()))
            .createdBy(request.principal())
            .createdAt(now)
            .updatedAt(now)
            .version(0)
            .build();
    payments.insert(created);
    Payment payment = payments.find(id).orElseThrow();
    timeline.record(payment, null, PaymentStatus.CREATED, "CREATED", null, request.principal());
    return command.method() == PaymentMethod.CARD
        ? startCardAuthorization(payment, request.principal())
        : authorizeWallet(payment, merchant, request.principal());
  }

  /**
   * Starts a capture of {@code amountMinor}, which must not exceed the authorized amount. With a
   * request, its key is claimed first; without one (automatic capture) no key is involved. A WALLET
   * capture completes here: the hold is captured and the fee posted.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Start startCapture(
      PrincipalId principal, PaymentRequest request, PaymentId id, long amountMinor) {
    if (request != null) {
      keys.setLockTimeout(settings.idempotencyLockTimeout());
      Optional<PaymentId> replay = claim(request, PaymentOperationType.CAPTURE_PAYMENT, id);
      if (replay.isPresent()) {
        return new Replay(replay.get());
      }
    }
    Payment payment = lock(id);
    PaymentRules.requireCapturable(payment, amountMinor);
    PaymentRules.requireNotExpired(payment, now());
    if (payment.method() == PaymentMethod.WALLET) {
      return new Done(captureWallet(payment, amountMinor, principal));
    }
    return send(payment, processorOf(payment), PaymentOperation.CAPTURE, amountMinor, principal);
  }

  /** Starts a cancel of an authorized payment. A WALLET cancel releases the hold here. */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Start startCancel(PrincipalId principal, PaymentRequest request, PaymentId id) {
    keys.setLockTimeout(settings.idempotencyLockTimeout());
    Optional<PaymentId> replay = claim(request, PaymentOperationType.CANCEL_PAYMENT, id);
    if (replay.isPresent()) {
      return new Replay(replay.get());
    }
    Payment payment = lock(id);
    PaymentRules.requireAuthorized(payment);
    if (payment.method() == PaymentMethod.WALLET) {
      ledger.releaseWalletHold(principal, payment.holdId().orElseThrow());
      Payment canceled = payments.update(payment.withStatus(PaymentStatus.CANCELED));
      record(payment, canceled, "WALLET_HOLD_RELEASED", null, principal);
      payments.checkConstraints();
      return new Done(canceled);
    }
    return send(payment, processorOf(payment), PaymentOperation.CANCEL, null, principal);
  }

  /**
   * Transaction B: records the processor's answer to a sent attempt and applies the transition. A
   * confirmed card capture posts its PAYMENT_CAPTURE transaction here, atomically with the status
   * change. If the attempt was meanwhile presumed interrupted by recovery, the answer is not
   * applied: the payment's outcome is unknown and is resolved by inquiry, which returns the same
   * answer.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Payment complete(AttemptId attemptId, ProcessorResult result, PrincipalId principal) {
    if (result.outcome() == AttemptOutcome.NOT_FOUND) {
      throw new IllegalArgumentException("only an inquiry can find no record");
    }
    Attempt unlocked = attempt(attemptId);
    if (unlocked.refundId().isPresent()) {
      throw new IllegalArgumentException("refund attempts are completed by RefundSteps");
    }
    Payment payment = lock(unlocked.paymentId());
    Attempt attempt = attempt(attemptId);
    if (attempt.outcome() != AttemptOutcome.PENDING) {
      return payment;
    }
    payments.completeAttempt(attemptId, result, now());
    if (attempt.operation() == PaymentOperation.FENCE) {
      return completeFence(payment, attempt, result, principal);
    }
    return apply(payment, attempt, result, principal, attempt.operation() + "_" + result.outcome());
  }

  private Payment completeFence(
      Payment payment, Attempt fence, ProcessorResult result, PrincipalId principal) {
    FenceState state = PaymentRules.afterFence(result.outcome());
    if (state == FenceState.PENDING) {
      metrics.resolution("FENCE_RETRY");
      return payments.update(
          payment.withNextResolutionAt(retryAt(payments.attempts(payment.id()))));
    }
    Payment saved = payments.update(payment.withFenceState(state).withNextResolutionAt(null));
    timeline.record(
        saved,
        payment.status(),
        saved.status(),
        state == FenceState.DONE ? "FENCE_CONFIRMED" : "FENCE_REJECTED",
        fence.id(),
        principal);
    if (state == FenceState.REJECTED) {
      log.warn(
          "Processor refused the fence of failed payment {} ({}); manual review needed",
          payment.id(),
          result.errorClass().orElse("no error class"));
    }
    metrics.resolution(state == FenceState.DONE ? "FENCED" : "FENCE_REJECTED");
    return saved;
  }

  /**
   * Applies a processor callback about the request {@code sent}, inside the caller's transaction,
   * which has already stored the callback; the payment row is locked here, after the inbox row, per
   * the lock order. The callback resolves the operation only while that operation is in flight or
   * unknown under the callback's key, through the same transition logic as a processor answer or
   * inquiry; pending requests about it are completed with the callback's outcome, so their late
   * answers are ignored. Otherwise the callback is compared with the definite outcome on record and
   * changes nothing, so a payment never moves backwards on a late or contradicting callback.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public Evidence applyEvidence(Attempt sent, ProcessorCallback callback, PrincipalId principal) {
    Payment payment = lock(sent.paymentId());
    List<Attempt> attempts = payments.attempts(payment.id());
    PaymentOperation operation = sent.operation();
    boolean awaiting =
        (payment.status().inFlight() || payment.status().unknown())
            && PaymentOperation.pendingIn(payment.status()).filter(operation::equals).isPresent()
            && lastSent(attempts, operation).processorKey().equals(sent.processorKey());
    Optional<AttemptOutcome> recorded =
        attempts.stream()
            .filter(a -> a.operation() == operation && a.processorKey().equals(sent.processorKey()))
            .filter(a -> a.outcome().recordedByProcessor())
            .reduce((first, second) -> second)
            .map(Attempt::outcome);
    CallbackRules.Verdict verdict =
        CallbackRules.verdict(
            awaiting,
            recorded,
            callback,
            sent.amountMinor().map(OptionalLong::of).orElse(OptionalLong.empty()));
    if (verdict != CallbackRules.Verdict.APPLY) {
      return new Evidence(verdict, payment);
    }
    Instant now = now();
    for (Attempt pending : attempts) {
      if (pending.outcome() == AttemptOutcome.PENDING && pending.refundId().isEmpty()) {
        payments.completeAttempt(pending.id(), callback.asResult(), now);
      }
    }
    Payment saved =
        apply(payment, sent, callback.asResult(), principal, "CALLBACK_" + callback.outcome());
    metrics.resolution("CALLBACK");
    return new Evidence(verdict, saved);
  }

  /**
   * When to try resolving again: backs off exponentially in the number of inquiries already made,
   * with jitter, so payments left unknown by one processor outage do not all return together.
   */
  private Instant retryAt(List<Attempt> attempts) {
    int inquiries =
        (int)
            attempts.stream()
                .filter(
                    a -> a.kind() == AttemptKind.INQUIRY || a.operation() == PaymentOperation.FENCE)
                .count();
    return now()
        .plus(
            PaymentRules.backoff(
                settings.resolutionDelay(),
                settings.resolutionMaxDelay(),
                inquiries,
                ThreadLocalRandom.current().nextDouble()));
  }

  /**
   * Starts resolving an unknown outcome: records a PENDING inquiry, to the payment's own processor,
   * about the last request sent for the pending operation, under that request's key. Returns empty
   * if the payment's outcome is no longer unknown or another resolution is already in progress.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Optional<Send> startResolution(PaymentId id) {
    Payment payment = lock(id);
    boolean fencing = payment.fenceState().filter(FenceState.PENDING::equals).isPresent();
    if (!payment.status().unknown() && !fencing) {
      return Optional.empty();
    }
    List<Attempt> attempts = payments.attempts(id);
    if (attempts.stream().anyMatch(a -> a.outcome() == AttemptOutcome.PENDING)) {
      return Optional.empty();
    }
    if (fencing) {
      Attempt fence =
          fenceAttempt(payment, lastSent(attempts, PaymentOperation.AUTHORIZE), attempts);
      payments.insertAttempt(fence);
      Payment leased =
          payments.update(payment.withNextResolutionAt(now().plus(settings.resolutionLease())));
      return Optional.of(new Send(leased, fence, processorOf(payment)));
    }
    Processor processor = processorOf(payment);
    if (!processors.acceptingInquiries(processor)) {
      payments.update(payment.withNextResolutionAt(retryAt(attempts)));
      metrics.resolution("DEFERRED");
      return Optional.empty();
    }
    PaymentOperation operation = PaymentOperation.pendingIn(payment.status()).orElseThrow();
    Attempt sent = lastSent(attempts, operation);
    Attempt inquiry =
        newAttempt(payment, sent.processorId(), operation, AttemptKind.INQUIRY, sent, attempts);
    payments.insertAttempt(inquiry);
    Payment leased =
        payments.update(payment.withNextResolutionAt(now().plus(settings.resolutionLease())));
    return Optional.of(new Send(leased, inquiry, processor));
  }

  /**
   * Records an inquiry's answer. A recorded result resolves the payment as the original answer
   * would have. No record: within the settle window, wait; after it, an authorization fails (it
   * never took effect) and a capture or cancel is re-sent under the same key, returned here to be
   * sent. An inconclusive inquiry schedules another.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Optional<Send> completeInquiry(
      AttemptId attemptId, ProcessorResult result, PrincipalId principal) {
    Attempt unlocked = attempt(attemptId);
    Payment payment = lock(unlocked.paymentId());
    Attempt inquiry = attempt(attemptId);
    if (inquiry.outcome() != AttemptOutcome.PENDING) {
      return Optional.empty();
    }
    payments.completeAttempt(attemptId, result, now());
    if (!payment.status().unknown()
        || PaymentOperation.pendingIn(payment.status()).orElseThrow() != inquiry.operation()) {
      return Optional.empty();
    }
    switch (result.outcome()) {
      case SUCCEEDED, DECLINED, FAILED_DEFINITE -> {
        apply(payment, inquiry, result, principal, "INQUIRY_" + result.outcome());
        metrics.resolution("RESOLVED");
        return Optional.empty();
      }
      case NOT_FOUND -> {
        List<Attempt> attempts = payments.attempts(payment.id());
        Attempt sent = lastSent(attempts, inquiry.operation());
        switch (PaymentRules.afterNoRecord(
            inquiry.operation(), sent.sentAt(), now(), settings.settleWindow())) {
          case WAIT -> {
            payments.update(payment.withNextResolutionAt(retryAt(attempts)));
            metrics.resolution("WAITING");
            return Optional.empty();
          }
          case FAIL -> {
            Payment failed =
                payments.update(
                    payment
                        .withStatus(PaymentStatus.FAILED, PROCESSOR_NO_RECORD)
                        .withFenceState(FenceState.PENDING)
                        .withNextResolutionAt(now().plus(settings.resolutionLease())));
            record(payment, failed, "NO_RECORD_AFTER_SETTLE_WINDOW", attemptId, principal);
            Attempt fence = fenceAttempt(failed, sent, attempts);
            payments.insertAttempt(fence);
            metrics.resolution("FAILED_NO_RECORD");
            return Optional.of(new Send(failed, fence, processorOf(payment)));
          }
          case RETRY_SAME_KEY -> {
            Attempt resend =
                newAttempt(
                    payment,
                    sent.processorId(),
                    inquiry.operation(),
                    AttemptKind.SEND,
                    sent,
                    attempts);
            payments.insertAttempt(resend);
            Payment leased =
                payments.update(
                    payment.withNextResolutionAt(now().plus(settings.resolutionLease())));
            metrics.resolution("RESENT");
            return Optional.of(new Send(leased, resend, processorOf(payment)));
          }
          default -> throw new IllegalStateException();
        }
      }
      default -> {
        payments.update(payment.withNextResolutionAt(retryAt(payments.attempts(payment.id()))));
        metrics.resolution("INCONCLUSIVE");
        return Optional.empty();
      }
    }
  }

  /**
   * Leases up to {@code limit} unknown payments due for resolution, so concurrent resolvers take
   * different payments.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public List<PaymentId> leaseDue(int limit) {
    Instant now = now();
    return payments.leaseUnknown(now, now.plus(settings.resolutionLease()), limit);
  }

  /**
   * Crash recovery: completes, as UNKNOWN, attempts still pending longer than the request timeouts
   * plus a margin (the process that sent them is presumed gone), and moves their in-flight payments
   * to the matching unknown state for the resolver; an interrupted refund becomes UNKNOWN in the
   * same way. Payments locked by a live request are skipped.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public int recoverInterrupted(int limit) {
    Instant now = now();
    List<Interrupted> interrupted =
        payments.lockInterrupted(now.minus(settings.interruptedAfter()), limit);
    for (Interrupted i : interrupted) {
      payments.completeAttempt(
          i.attempt().id(), ProcessorResult.of(AttemptOutcome.UNKNOWN, null, "INTERRUPTED"), now);
      Payment payment = i.payment();
      if (i.attempt().refundId().isPresent()) {
        recoverRefund(payment, i.attempt(), now);
      } else if (payment.status().inFlight()) {
        PaymentOperation operation = PaymentOperation.pendingIn(payment.status()).orElseThrow();
        Payment unknown =
            payments.update(payment.withStatus(operation.unknown()).withNextResolutionAt(now));
        record(payment, unknown, "RECOVERED", i.attempt().id(), HoldService.SYSTEM_PRINCIPAL);
      } else {
        payments.update(payment.withNextResolutionAt(now));
      }
    }
    metrics.recovered(interrupted.size());
    return interrupted.size();
  }

  private void recoverRefund(Payment payment, Attempt attempt, Instant now) {
    Refund refund = refunds.find(attempt.refundId().orElseThrow()).orElseThrow();
    if (refund.status().terminal()) {
      return;
    }
    Refund unknown =
        (refund.status() == RefundStatus.UNKNOWN
                ? refund
                : refund.withStatus(RefundStatus.UNKNOWN, now))
            .withNextResolutionAt(now);
    refunds.update(unknown);
    timeline.recordRefund(
        payment,
        payment.status(),
        payment.status(),
        unknown,
        "REFUND_RECOVERED",
        attempt.id(),
        HoldService.SYSTEM_PRINCIPAL);
  }

  private Start startCardAuthorization(Payment payment, PrincipalId principal) {
    Optional<Processor> chosen =
        parties.routable(payment.ledgerId(), payment.currency()).stream()
            .filter(processors::accepting)
            .findFirst();
    if (chosen.isEmpty()) {
      Payment failed =
          payments.update(payment.withStatus(PaymentStatus.FAILED, NO_PROCESSOR_AVAILABLE));
      record(payment, failed, NO_PROCESSOR_AVAILABLE, null, principal);
      return new Done(failed);
    }
    Processor processor = chosen.get();
    return send(
        payment.withProcessor(processor.id()),
        processor,
        PaymentOperation.AUTHORIZE,
        payment.amountMinor(),
        principal);
  }

  private Start authorizeWallet(Payment payment, Merchant merchant, PrincipalId principal) {
    Hold hold;
    try {
      hold =
          savepoint.execute(status ->
              ledger.authorizeWalletHold(
                  principal,
                  new AuthorizeHoldCommand(
                      payment.ledgerId(),
                      payment.walletAccountId().orElseThrow(),
                      merchant.payableAccountId(),
                      Money.of(payment.amountMinor(), payment.currency()),
                      now().plus(settings.walletHoldExpiry()),
                      "Payment " + payment.id(),
                      payment.externalReference().orElse(null))));
    } catch (LedgerException e) {
      if (e.code() != LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE) {
        throw e;
      }
      Payment declined =
          payments.update(payment.withStatus(PaymentStatus.DECLINED, INSUFFICIENT_FUNDS));
      record(payment, declined, "WALLET_INSUFFICIENT_FUNDS", null, principal);
      return new Done(declined);
    }
    Payment authorized =
        payments.update(
            payment
                .withHold(hold.id())
                .withAuthorizationExpiresAt(hold.expiresAt())
                .withStatus(PaymentStatus.AUTHORIZED));
    record(payment, authorized, "WALLET_HOLD_AUTHORIZED", null, principal);
    payments.checkConstraints();
    return new Done(authorized);
  }

  private Payment captureWallet(Payment payment, long amountMinor, PrincipalId principal) {
    long fee = Fees.fee(amountMinor, payment.feeBps(), payment.feeFixedMinor());
    Account feeAccount = feeAccount(payment);
    WalletCapture capture =
        ledger.captureWalletHold(
            principal,
            payment.holdId().orElseThrow(),
            Money.of(amountMinor, payment.currency()),
            feeAccount.id(),
            Money.of(fee, payment.currency()),
            payment.externalReference().orElse(null));
    Payment captured =
        payments.update(
            payment.withCapture(
                amountMinor, fee, feeAccount.id(), null, capture.feeTransactionId().orElse(null)));
    record(payment, captured, "WALLET_HOLD_CAPTURED", null, principal);
    payments.checkConstraints();
    return captured;
  }

  private Send send(
      Payment payment,
      Processor processor,
      PaymentOperation operation,
      Long amountMinor,
      PrincipalId principal) {
    Payment moved = payments.update(payment.withStatus(operation.inFlight()));
    List<Attempt> attempts = payments.attempts(payment.id());
    Attempt attempt =
        new Attempt(
            AttemptId.random(),
            payment.id(),
            processor.id(),
            operation,
            AttemptKind.SEND,
            PaymentRules.processorKey(payment.id(), operation, attempts),
            nextAttemptNo(attempts),
            Optional.ofNullable(amountMinor),
            now(),
            Optional.empty(),
            AttemptOutcome.PENDING,
            Optional.empty(),
            Optional.empty(),
            Optional.empty());
    payments.insertAttempt(attempt);
    record(payment, moved, operation + "_SENT", attempt.id(), principal);
    return new Send(moved, attempt, processor);
  }

  /**
   * Applies a definite or unknown outcome of {@code attempt}'s operation to a locked payment that
   * is in the operation's in-flight or unknown state.
   */
  private Payment apply(
      Payment payment,
      Attempt attempt,
      ProcessorResult result,
      PrincipalId principal,
      String cause) {
    PaymentOperation operation = attempt.operation();
    PaymentStatus next = PaymentRules.after(operation, result.outcome());
    if (next == payment.status()) {
      return payments.update(
          payment.withNextResolutionAt(retryAt(payments.attempts(payment.id()))));
    }
    Payment changed =
        switch (next) {
          case AUTHORIZED ->
              operation == PaymentOperation.AUTHORIZE
                  ? payment
                      .withProcessorReference(
                          result
                              .reference()
                              .orElseThrow(() ->
                                  new IllegalStateException(
                                      "an authorization result carries its reference")))
                      .withAuthorizationExpiresAt(cardAuthorizationExpiry(payment))
                      .withStatus(next)
                  : payment.withStatus(next);
          case DECLINED, FAILED -> payment.withStatus(next, PaymentRules.failureCode(result));
          case CAPTURED -> captureCard(payment, attempt.amountMinor().orElseThrow(), principal);
          case CANCELED -> payment.withStatus(next);
          case AUTH_UNKNOWN, CAPTURE_UNKNOWN, CANCEL_UNKNOWN ->
              payment.withStatus(next).withNextResolutionAt(retryAt(List.of()));
          default -> throw new IllegalStateException(operation + " cannot lead to " + next);
        };
    if (!next.unknown()) {
      changed = changed.withNextResolutionAt(null);
    }
    Payment saved = payments.update(changed);
    record(payment, saved, cause, attempt.id(), principal);
    if (next == PaymentStatus.CAPTURED) {
      payments.checkConstraints();
    }
    return saved;
  }

  /**
   * The card authorization's expiry: the processor's validity window counted from the first
   * authorization request, which is no later than the processor's own start of the window, so the
   * payment expires no later than the processor's authorization does.
   */
  private Instant cardAuthorizationExpiry(Payment payment) {
    Instant firstRequest =
        payments.attempts(payment.id()).stream()
            .filter(a -> a.operation() == PaymentOperation.AUTHORIZE)
            .map(Attempt::sentAt)
            .min(Instant::compareTo)
            .orElseThrow(
                () -> new IllegalStateException("payment " + payment.id() + " was never sent"));
    return firstRequest.plus(settings.cardAuthorizationValidity());
  }

  /**
   * Expires the authorized payment whose authorization expired longest ago, if any, attributed to
   * the system principal. A card payment has no ledger effect to undo; a wallet payment's hold
   * expires in the same transaction, discarding its pending entries.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Optional<Payment> expireNext() {
    Optional<Payment> due = payments.lockNextExpired(now());
    if (due.isEmpty()) {
      return Optional.empty();
    }
    Payment payment = due.get();
    if (payment.method() == PaymentMethod.WALLET) {
      ledger.expireWalletHold(payment.holdId().orElseThrow());
    }
    Payment expired =
        payments.update(payment.withStatus(PaymentStatus.EXPIRED).withNextResolutionAt(null));
    record(payment, expired, "AUTHORIZATION_EXPIRED", null, HoldService.SYSTEM_PRINCIPAL);
    payments.checkConstraints();
    return Optional.of(expired);
  }

  private Payment captureCard(Payment payment, long amountMinor, PrincipalId principal) {
    Processor processor = processorOf(payment);
    Merchant merchant = parties.findMerchant(payment.merchantId()).orElseThrow();
    long fee = Fees.fee(amountMinor, payment.feeBps(), payment.feeFixedMinor());
    Account feeAccount = feeAccount(payment);
    TransactionId capture =
        ledger.postCardCapture(
            principal,
            payment.ledgerId(),
            processor.receivableAccountId(),
            merchant.payableAccountId(),
            feeAccount.id(),
            Money.of(amountMinor, payment.currency()),
            Money.of(fee, payment.currency()),
            "Capture of payment " + payment.id(),
            payment.externalReference().orElse(null));
    return payment.withCapture(amountMinor, fee, feeAccount.id(), capture, null);
  }

  private void validate(Merchant merchant, CreatePaymentCommand command) {
    if (!command.amount().currency().equals(merchant.currency())) {
      throw new PaymentException(
          PaymentErrorCode.PAYMENT_CURRENCY_MISMATCH,
          "merchant "
              + merchant.code()
              + " is paid in "
              + merchant.currency()
              + ", not "
              + command.amount().currency());
    }
    if (command.amount().amountMinor() <= 0) {
      throw new PaymentException(PaymentErrorCode.INVALID_PAYMENT, "amount must be positive");
    }
    if (command.method() == PaymentMethod.CARD) {
      if (command.walletAccountId() != null
          || command.cardToken() == null
          || !CARD_TOKEN.matcher(command.cardToken()).matches()
          || DIGIT_RUN.matcher(command.cardToken()).find()) {
        throw new PaymentException(
            PaymentErrorCode.INVALID_PAYMENT,
            "a CARD payment needs a simulated card token (tok_ followed by up to 124 letters,"
                + " digits or underscores, with no run of 12 or more digits) and no wallet");
      }
    } else {
      if (command.cardToken() != null || command.walletAccountId() == null) {
        throw new PaymentException(
            PaymentErrorCode.INVALID_PAYMENT,
            "a WALLET payment needs a wallet account and no card");
      }
      Optional<Account> wallet = ledger.account(command.walletAccountId());
      if (wallet.isEmpty()
          || !wallet.get().ledgerId().equals(merchant.ledgerId())
          || !wallet.get().currency().equals(merchant.currency())
          || wallet.get().id().equals(merchant.payableAccountId())) {
        throw new PaymentException(
            PaymentErrorCode.WALLET_ACCOUNT_INVALID,
            "wallet account "
                + command.walletAccountId()
                + " is not an account of the merchant's ledger in "
                + merchant.currency());
      }
    }
    if (ledger.feeRevenueAccount(merchant.ledgerId(), merchant.currency()).isEmpty()) {
      throw new PaymentException(
          PaymentErrorCode.FEE_ACCOUNT_MISSING,
          "the ledger has no fee revenue account in " + merchant.currency());
    }
  }

  private Optional<PaymentId> claim(
      PaymentRequest request, PaymentOperationType operation, PaymentId target) {
    if (keys.claim(
        request.principal(), request.key(), operation.name(), target, request.fingerprint())) {
      return Optional.empty();
    }
    BoundKey bound =
        keys.find(request.principal(), request.key())
            .orElseThrow(
                () -> new IllegalStateException("idempotency key " + request.key() + " vanished"));
    if (!bound.operation().equals(operation.name())
        || !MessageDigest.isEqual(bound.fingerprint(), request.fingerprint())) {
      throw new PaymentException(
          PaymentErrorCode.IDEMPOTENCY_KEY_REUSED,
          "idempotency key " + request.key() + " was used for a different request");
    }
    return Optional.of(bound.paymentId());
  }

  private void record(
      Payment before, Payment after, String cause, AttemptId attempt, PrincipalId principal) {
    timeline.record(after, before.status(), after.status(), cause, attempt, principal);
    metrics.status(after.method(), after.status());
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

  private Account feeAccount(Payment payment) {
    return ledger
        .feeRevenueAccount(payment.ledgerId(), payment.currency())
        .orElseThrow(() ->
            new PaymentException(
                PaymentErrorCode.FEE_ACCOUNT_MISSING,
                "the ledger has no fee revenue account in " + payment.currency()));
  }

  private static Attempt lastSent(List<Attempt> attempts, PaymentOperation operation) {
    return attempts.stream()
        .filter(a -> a.kind() == AttemptKind.SEND && a.operation() == operation)
        .max(Comparator.comparingInt(Attempt::attemptNo))
        .orElseThrow(() -> new IllegalStateException("no " + operation + " was sent"));
  }

  private Attempt newAttempt(
      Payment payment,
      com.ledgerline.payments.domain.ProcessorId processor,
      PaymentOperation operation,
      AttemptKind kind,
      Attempt original,
      List<Attempt> attempts) {
    return new Attempt(
        AttemptId.random(),
        payment.id(),
        processor,
        operation,
        kind,
        original.processorKey(),
        nextAttemptNo(attempts),
        original.amountMinor(),
        now(),
        Optional.empty(),
        AttemptOutcome.PENDING,
        Optional.empty(),
        Optional.empty(),
        Optional.empty());
  }

  /** A fence: a cancel without amount, to the same processor, under the authorization's key. */
  private Attempt fenceAttempt(Payment payment, Attempt authorization, List<Attempt> attempts) {
    return new Attempt(
        AttemptId.random(),
        payment.id(),
        authorization.processorId(),
        PaymentOperation.FENCE,
        AttemptKind.SEND,
        authorization.processorKey(),
        nextAttemptNo(attempts),
        Optional.empty(),
        now(),
        Optional.empty(),
        AttemptOutcome.PENDING,
        Optional.empty(),
        Optional.empty(),
        Optional.empty());
  }

  private static int nextAttemptNo(List<Attempt> attempts) {
    return attempts.stream().mapToInt(Attempt::attemptNo).max().orElse(0) + 1;
  }

  private Instant now() {
    return clock.instant().truncatedTo(ChronoUnit.MICROS);
  }
}
