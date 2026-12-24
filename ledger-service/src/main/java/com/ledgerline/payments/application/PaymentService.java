package com.ledgerline.payments.application;

import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payments.application.PaymentSteps.Done;
import com.ledgerline.payments.application.PaymentSteps.Replay;
import com.ledgerline.payments.application.PaymentSteps.Send;
import com.ledgerline.payments.application.PaymentSteps.Start;
import com.ledgerline.payments.domain.AttemptKind;
import com.ledgerline.payments.domain.CaptureMode;
import com.ledgerline.payments.domain.Payment;
import com.ledgerline.payments.domain.PaymentErrorCode;
import com.ledgerline.payments.domain.PaymentException;
import com.ledgerline.payments.domain.PaymentId;
import com.ledgerline.payments.domain.PaymentOperation;
import com.ledgerline.payments.domain.PaymentStatus;
import com.ledgerline.payments.domain.ProcessorResult;
import com.ledgerline.payments.domain.Refund;
import com.ledgerline.payments.domain.RefundId;
import com.ledgerline.payments.domain.RefundStatus;
import com.ledgerline.payments.persistence.PaymentRepository;
import com.ledgerline.payments.persistence.RefundRepository;
import java.util.Optional;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Payment operations. Each runs the two-transaction protocol: transaction A starts the operation
 * and commits, the processor is called with no transaction open, and transaction B records the
 * answer. If recording the answer fails (or the process stops) after the processor answered, the
 * payment stays in flight with a pending attempt; crash recovery later marks it unknown and the
 * resolver learns the answer from the same processor, so no ledger effect is lost or duplicated.
 */
@Service
public class PaymentService {

  private static final Logger log = LoggerFactory.getLogger(PaymentService.class);

  private final PaymentSteps steps;
  private final RefundSteps refundSteps;
  private final PaymentRepository payments;
  private final RefundRepository refunds;
  private final ProcessorClient processors;
  private final ProcessorCallObserver observer;
  private final PaymentMetrics metrics;

  PaymentService(
      PaymentSteps steps,
      RefundSteps refundSteps,
      PaymentRepository payments,
      RefundRepository refunds,
      ProcessorClient processors,
      ObjectProvider<ProcessorCallObserver> observer,
      PaymentMetrics metrics) {
    this.steps = steps;
    this.refundSteps = refundSteps;
    this.payments = payments;
    this.refunds = refunds;
    this.processors = processors;
    this.observer = observer.getIfAvailable(() -> ProcessorCallObserver.NONE);
    this.metrics = metrics;
  }

  /**
   * Creates and authorizes a payment; with AUTOMATIC capture, captures it in full once authorized.
   */
  public PaymentOutcome create(PaymentRequest request, CreatePaymentCommand command) {
    Start start = steps.startCreate(request, command);
    if (start instanceof Replay replay) {
      return replay(replay.paymentId(), request.principal());
    }
    Payment payment = run(start, request.principal());
    if (payment.status() == PaymentStatus.AUTHORIZED
        && payment.captureMode() == CaptureMode.AUTOMATIC) {
      payment = captureAutomatically(payment, request.principal());
    }
    return new PaymentOutcome(view(payment.id()), false);
  }

  public PaymentOutcome capture(PaymentRequest request, PaymentId id, long amountMinor) {
    Start start = steps.startCapture(request.principal(), request, id, amountMinor);
    if (start instanceof Replay replay) {
      return replay(replay.paymentId(), request.principal());
    }
    run(start, request.principal());
    return new PaymentOutcome(view(id), false);
  }

  public PaymentOutcome cancel(PaymentRequest request, PaymentId id) {
    Start start = steps.startCancel(request.principal(), request, id);
    if (start instanceof Replay replay) {
      return replay(replay.paymentId(), request.principal());
    }
    run(start, request.principal());
    return new PaymentOutcome(view(id), false);
  }

  /**
   * Refunds {@code amountMinor} of a captured payment. A replay returns the refund as it now
   * stands, after first trying to resolve it if its outcome is unknown.
   */
  public RefundOutcome refund(
      PaymentRequest request, PaymentId id, long amountMinor, String reason) {
    RefundSteps.Started started = refundSteps.start(request, id, amountMinor, reason);
    if (started.replayed()) {
      if (findRefund(started.refundId()).status() == RefundStatus.UNKNOWN) {
        resolveRefund(started.refundId(), request.principal());
      }
      return new RefundOutcome(findRefund(started.refundId()), true);
    }
    started.send().ifPresent(send -> executeRefund(send, request.principal()));
    return new RefundOutcome(findRefund(started.refundId()), false);
  }

  /**
   * Resolves a refund whose outcome is unknown with its payment's processor. Returns false if there
   * was nothing to do.
   */
  public boolean resolveRefund(RefundId id, PrincipalId principal) {
    Optional<Send> inquiry = refundSteps.startResolution(id);
    if (inquiry.isEmpty()) {
      return false;
    }
    ProcessorResult answer = call(inquiry.get());
    Optional<Send> resend;
    try {
      observer.beforeOutcomeRecorded(inquiry.get().attempt().id(), answer);
      resend = refundSteps.completeInquiry(inquiry.get().attempt().id(), answer, principal);
    } catch (RuntimeException e) {
      log.warn(
          "Inquiry answer for refund {} not recorded; recovery will retry ({})",
          id,
          e.getClass().getSimpleName());
      return true;
    }
    resend.ifPresent(send -> executeRefund(send, principal));
    return true;
  }

  public Optional<Refund> refund(RefundId id) {
    return refunds.find(id);
  }

  /**
   * Resolves a payment whose outcome is unknown by asking its own processor, never another one.
   * Returns false if there was nothing to do (not unknown, or a resolution already in progress).
   */
  public boolean resolve(PaymentId id, PrincipalId principal) {
    Optional<Send> inquiry = steps.startResolution(id);
    if (inquiry.isEmpty()) {
      return false;
    }
    if (inquiry.get().attempt().kind() == AttemptKind.SEND) {
      execute(inquiry.get(), principal);
      return true;
    }
    ProcessorResult answer = call(inquiry.get());
    Optional<Send> resend;
    try {
      observer.beforeOutcomeRecorded(inquiry.get().attempt().id(), answer);
      resend = steps.completeInquiry(inquiry.get().attempt().id(), answer, principal);
    } catch (RuntimeException e) {
      log.warn(
          "Inquiry answer for payment {} not recorded; recovery will retry ({})",
          id,
          e.getClass().getSimpleName());
      return true;
    }
    resend.ifPresent(send -> execute(send, principal));
    if (inquiry.get().attempt().operation() == PaymentOperation.AUTHORIZE) {
      captureAutomatically(id, principal);
    }
    return true;
  }

  /**
   * Starts the full capture of an AUTOMATIC payment left authorized (the request that authorized it
   * ended before capturing). Returns false if the payment is not in that state.
   */
  public boolean captureAutomatically(PaymentId id, PrincipalId principal) {
    Payment payment = payments.find(id).orElseThrow();
    if (payment.status() != PaymentStatus.AUTHORIZED
        || payment.captureMode() != CaptureMode.AUTOMATIC) {
      return false;
    }
    captureAutomatically(payment, principal);
    return true;
  }

  @Transactional(readOnly = true, isolation = Isolation.REPEATABLE_READ)
  public Optional<PaymentView> find(PaymentId id) {
    return payments
        .find(id)
        .map(p ->
            new PaymentView(p, payments.attempts(id), payments.events(id), refunds.forPayment(id)));
  }

  private Payment captureAutomatically(Payment payment, PrincipalId principal) {
    try {
      return run(
          steps.startCapture(principal, null, payment.id(), payment.amountMinor()), principal);
    } catch (PaymentException e) {
      log.info("Automatic capture of payment {} not started: {}", payment.id(), e.code().name());
      return payments.find(payment.id()).orElseThrow();
    }
  }

  /** A replay never re-executes; an unknown outcome is first resolved with the same processor. */
  private PaymentOutcome replay(PaymentId id, PrincipalId principal) {
    Payment payment = payments.find(id).orElseThrow();
    if (payment.status().unknown()) {
      resolve(id, principal);
    }
    return new PaymentOutcome(view(id), true);
  }

  private Payment run(Start start, PrincipalId principal) {
    return switch (start) {
      case Done done -> done.payment();
      case Send send -> execute(send, principal);
      case Replay replay -> throw new IllegalStateException("replays are handled by the caller");
    };
  }

  private Payment execute(Send send, PrincipalId principal) {
    ProcessorResult answer = call(send);
    try {
      observer.beforeOutcomeRecorded(send.attempt().id(), answer);
      return steps.complete(send.attempt().id(), answer, principal);
    } catch (RuntimeException e) {
      log.warn(
          "Processor answer for payment {} not recorded; recovery will resolve it ({})",
          send.payment().id(),
          e.getClass().getSimpleName());
      return payments.find(send.payment().id()).orElseThrow();
    }
  }

  private void executeRefund(Send send, PrincipalId principal) {
    ProcessorResult answer = call(send);
    try {
      observer.beforeOutcomeRecorded(send.attempt().id(), answer);
      refundSteps.complete(send.attempt().id(), answer, principal);
    } catch (RuntimeException e) {
      log.warn(
          "Processor answer for a refund of payment {} not recorded; recovery will resolve it ({})",
          send.payment().id(),
          e.getClass().getSimpleName());
    }
  }

  private Refund findRefund(RefundId id) {
    return refunds
        .find(id)
        .orElseThrow(() ->
            new PaymentException(
                PaymentErrorCode.REFUND_NOT_FOUND, "refund " + id + " does not exist"));
  }

  private ProcessorResult call(Send send) {
    var attempt = send.attempt();
    var processor = send.processor();
    Payment payment = send.payment();
    ProcessorResult result;
    if (attempt.kind() == AttemptKind.INQUIRY) {
      result = processors.inquire(processor, attempt.processorKey(), attempt.operation());
    } else {
      result =
          switch (attempt.operation()) {
            case AUTHORIZE ->
                processors.authorize(
                    processor,
                    attempt.processorKey(),
                    attempt.amountMinor().orElseThrow(),
                    payment.currency(),
                    payment.cardToken().orElseThrow());
            case CAPTURE ->
                processors.capture(
                    processor,
                    attempt.processorKey(),
                    payment.processorReference().orElseThrow(),
                    attempt.amountMinor().orElseThrow());
            case CANCEL ->
                processors.cancel(
                    processor, attempt.processorKey(), payment.processorReference().orElseThrow());
            case FENCE -> processors.fence(processor, attempt.processorKey());
            case REFUND ->
                processors.refund(
                    processor,
                    attempt.processorKey(),
                    payment.processorReference().orElseThrow(),
                    attempt.amountMinor().orElseThrow());
          };
    }
    metrics.processorCall(processor.code(), attempt.operation(), attempt.kind().name(), result);
    return result;
  }

  private PaymentView view(PaymentId id) {
    return payments
        .find(id)
        .map(p ->
            new PaymentView(p, payments.attempts(id), payments.events(id), refunds.forPayment(id)))
        .orElseThrow(() ->
            new PaymentException(
                PaymentErrorCode.PAYMENT_NOT_FOUND, "payment " + id + " does not exist"));
  }
}
