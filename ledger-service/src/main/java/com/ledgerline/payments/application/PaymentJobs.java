package com.ledgerline.payments.application;

import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.payments.domain.PaymentId;
import com.ledgerline.payments.domain.RefundId;
import com.ledgerline.payments.persistence.PaymentRepository;
import java.time.Clock;
import java.util.List;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

/**
 * Background work on payments, run by {@link PaymentScheduling} when enabled and called directly by
 * tests: crash recovery of interrupted attempts, resolution of unknown outcomes, retries of stored
 * processor callbacks, automatic captures left unstarted and expiry of authorizations. Each step is
 * safe to run concurrently with itself, on several instances, and with client requests: payments
 * are taken under row locks with SKIP LOCKED or a lease.
 */
@Component
public class PaymentJobs {

  private static final Logger log = LoggerFactory.getLogger(PaymentJobs.class);

  private final PaymentSteps steps;
  private final RefundSteps refundSteps;
  private final PaymentService service;
  private final CallbackService callbacks;
  private final PaymentRepository payments;
  private final PaymentSettings settings;
  private final Clock clock;
  private final int batchSize;

  PaymentJobs(
      PaymentSteps steps,
      RefundSteps refundSteps,
      PaymentService service,
      CallbackService callbacks,
      PaymentRepository payments,
      PaymentSettings settings,
      Clock clock,
      @Value("${ledgerline.payments.jobs.batch-size:50}") int batchSize) {
    if (batchSize < 1) {
      throw new IllegalArgumentException("batch-size must be positive");
    }
    this.steps = steps;
    this.refundSteps = refundSteps;
    this.service = service;
    this.callbacks = callbacks;
    this.payments = payments;
    this.settings = settings;
    this.clock = clock;
    this.batchSize = batchSize;
  }

  /** Moves payments whose processor request was interrupted to their unknown state. */
  public int recoverInterrupted() {
    return steps.recoverInterrupted(batchSize);
  }

  /** Resolves unknown payments and refunds that are due, each with its payment's own processor. */
  public int resolveDue() {
    List<PaymentId> due = steps.leaseDue(batchSize);
    int resolved = 0;
    for (PaymentId id : due) {
      try {
        if (service.resolve(id, HoldService.SYSTEM_PRINCIPAL)) {
          resolved++;
        }
      } catch (RuntimeException e) {
        log.warn(
            "Resolution of payment {} failed; it is retried after its lease ({})",
            id,
            e.getClass().getSimpleName());
      }
    }
    for (RefundId id : refundSteps.leaseDue(batchSize)) {
      try {
        if (service.resolveRefund(id, HoldService.SYSTEM_PRINCIPAL)) {
          resolved++;
        }
      } catch (RuntimeException e) {
        log.warn(
            "Resolution of refund {} failed; it is retried after its lease ({})",
            id,
            e.getClass().getSimpleName());
      }
    }
    return resolved;
  }

  /**
   * Processes again stored processor callbacks whose processing failed, and unmatched ones still
   * within their retry window.
   */
  public int retryCallbacks() {
    return callbacks.retryDue(batchSize);
  }

  /**
   * Expires up to a batch of authorized payments past their authorization expiry, each in its own
   * transaction, so a wallet payment's hold and balance rows are locked in the global order.
   */
  public int expireAuthorizations() {
    int expired = 0;
    while (expired < batchSize && steps.expireNext().isPresent()) {
      expired++;
    }
    return expired;
  }

  /** Starts the captures of AUTOMATIC payments left authorized by an interrupted request. */
  public int captureLeftAuthorized() {
    List<PaymentId> left =
        payments.automaticCapturesNotStarted(
            clock.instant().minus(settings.interruptedAfter()), batchSize);
    int started = 0;
    for (PaymentId id : left) {
      try {
        if (service.captureAutomatically(id, HoldService.SYSTEM_PRINCIPAL)) {
          started++;
        }
      } catch (RuntimeException e) {
        log.warn(
            "Automatic capture of payment {} failed; the next run retries ({})",
            id,
            e.getClass().getSimpleName());
      }
    }
    return started;
  }
}
