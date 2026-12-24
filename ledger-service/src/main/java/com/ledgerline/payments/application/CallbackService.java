package com.ledgerline.payments.application;

import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.payments.domain.Attempt;
import com.ledgerline.payments.domain.CallbackRules;
import com.ledgerline.payments.domain.CallbackStatus;
import com.ledgerline.payments.domain.CaptureMode;
import com.ledgerline.payments.domain.PaymentId;
import com.ledgerline.payments.domain.PaymentStatus;
import com.ledgerline.payments.domain.ProcessorCallback;
import com.ledgerline.payments.persistence.CallbackRepository;
import com.ledgerline.payments.persistence.CallbackRepository.Received;
import com.ledgerline.payments.persistence.PaymentPartyRepository;
import com.ledgerline.payments.persistence.PaymentRepository;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.TransactionDefinition;
import org.springframework.transaction.support.TransactionTemplate;
import tools.jackson.databind.json.JsonMapper;

/**
 * Receives signed processor callbacks into the durable inbox and applies them.
 *
 * <p>A verified callback is stored and processed in one database transaction, which commits before
 * the processor is answered, so an acknowledged callback is never lost. Processing runs under a
 * savepoint: if it fails, the callback stays stored as PENDING and is retried by {@link #retryDue},
 * and the processor is still answered 2xx. A repeated delivery of an event is stored as DUPLICATE
 * without effect. Locks: the inbox row, then the payment row, then whatever the ledger takes.
 */
@Service
public class CallbackService {

  private static final Logger log = LoggerFactory.getLogger(CallbackService.class);

  /** The inbox row a delivery was stored as, and its processing result. */
  public record Receipt(UUID callbackId, CallbackStatus status) {}

  private record Processed(CallbackStatus status, Optional<PaymentId> authorized) {}

  private final CallbackRepository callbacks;
  private final PaymentRepository payments;
  private final PaymentPartyRepository parties;
  private final PaymentSteps steps;
  private final RefundSteps refundSteps;
  private final PaymentService service;
  private final CallbackSettings settings;
  private final PaymentMetrics metrics;
  private final JsonMapper json;
  private final Clock clock;
  private final CallbackProcessingObserver observer;
  private final TransactionTemplate transaction;
  private final TransactionTemplate savepoint;

  CallbackService(
      CallbackRepository callbacks,
      PaymentRepository payments,
      PaymentPartyRepository parties,
      PaymentSteps steps,
      RefundSteps refundSteps,
      PaymentService service,
      CallbackSettings settings,
      PaymentMetrics metrics,
      JsonMapper json,
      Clock clock,
      ObjectProvider<CallbackProcessingObserver> observer,
      PlatformTransactionManager transactionManager) {
    this.callbacks = callbacks;
    this.payments = payments;
    this.parties = parties;
    this.steps = steps;
    this.refundSteps = refundSteps;
    this.service = service;
    this.settings = settings;
    this.metrics = metrics;
    this.json = json;
    this.clock = clock;
    this.observer = observer.getIfAvailable(() -> CallbackProcessingObserver.NONE);
    this.transaction = new TransactionTemplate(transactionManager);
    this.transaction.setIsolationLevel(TransactionDefinition.ISOLATION_READ_COMMITTED);
    this.savepoint = new TransactionTemplate(transactionManager);
    this.savepoint.setPropagationBehavior(TransactionDefinition.PROPAGATION_NESTED);
  }

  /**
   * Verifies a delivery's signature against the secret its processor integration refers to. An
   * unknown integration code, or one whose secret is not configured, fails like a wrong signature,
   * so callers cannot probe which codes exist.
   */
  public CallbackSignature.Verdict verify(
      String integrationCode, String timestamp, String signature, String body) {
    Optional<String> secret =
        parties
            .findIntegration(integrationCode)
            .flatMap(integration -> settings.secret(integration.callbackSecretRef()));
    if (secret.isEmpty()) {
      return CallbackSignature.Verdict.BAD_SIGNATURE;
    }
    return CallbackSignature.verify(
        secret.get(), timestamp, body, signature, clock.instant(), settings.allowedSkew());
  }

  /**
   * Stores and applies a verified callback. Throws {@code CALLBACK_MALFORMED}, storing nothing, if
   * the body is not a well-formed callback.
   */
  public Receipt receive(String processorCode, String body) {
    ProcessorCallback callback = CallbackPayloads.parse(json, body);
    UUID id = UUID.randomUUID();
    Processed processed =
        transaction.execute(status -> {
          if (!callbacks.insertPending(id, processorCode, callback.eventId(), body)) {
            callbacks.insertDuplicate(id, processorCode, callback.eventId(), body);
            return new Processed(CallbackStatus.DUPLICATE, Optional.empty());
          }
          Received received = callbacks.lock(id).orElseThrow();
          return process(received, callback);
        });
    metrics.callback(processorCode, processed.status());
    processed.authorized().ifPresent(this::captureIfAutomatic);
    return new Receipt(id, processed.status());
  }

  /**
   * Processes again the stored callbacks that are due: those whose processing failed, and unmatched
   * ones still within their retry window. Safe to run concurrently: rows are taken with SKIP
   * LOCKED.
   */
  public int retryDue(int limit) {
    List<Processed> results = new ArrayList<>();
    transaction.executeWithoutResult(status -> {
      for (Received received : callbacks.lockDue(now(), limit)) {
        ProcessorCallback callback = CallbackPayloads.parse(json, received.rawBody());
        Processed processed = process(received, callback);
        metrics.callback(received.processorCode(), processed.status());
        results.add(processed);
      }
    });
    results.forEach(p -> p.authorized().ifPresent(this::captureIfAutomatic));
    return results.size();
  }

  private Processed process(Received received, ProcessorCallback callback) {
    try {
      return savepoint.execute(status -> apply(received, callback));
    } catch (RuntimeException e) {
      callbacks.retryLater(
          received.id(),
          now().plus(settings.retryDelay()),
          "processing failed: " + e.getClass().getSimpleName());
      log.warn(
          "Processing of callback {} from processor {} failed; it stays stored and is retried"
              + " ({})",
          received.id(),
          received.processorCode(),
          e.getClass().getSimpleName());
      return new Processed(received.status(), Optional.empty());
    }
  }

  private Processed apply(Received received, ProcessorCallback callback) {
    observer.beforeProcessing(received.id());
    Optional<Attempt> found =
        payments.findSent(
            received.processorCode(), callback.idempotencyKey(), callback.operation());
    if (found.isEmpty()) {
      Instant next = now().plus(settings.retryDelay());
      boolean retry = !next.isAfter(received.receivedAt().plus(settings.unmatchedWindow()));
      callbacks.unmatched(
          received.id(),
          retry ? next : null,
          retry
              ? "no request sent under this key yet"
              : "no request sent under this key within the retry window; review needed");
      return new Processed(CallbackStatus.UNMATCHED, Optional.empty());
    }
    Attempt sent = found.get();
    CallbackRules.Verdict verdict;
    Optional<PaymentId> authorized = Optional.empty();
    if (sent.refundId().isPresent()) {
      verdict = refundSteps.applyEvidence(sent, callback, HoldService.SYSTEM_PRINCIPAL);
    } else {
      PaymentSteps.Evidence evidence =
          steps.applyEvidence(sent, callback, HoldService.SYSTEM_PRINCIPAL);
      verdict = evidence.verdict();
      if (verdict == CallbackRules.Verdict.APPLY
          && evidence.payment().status() == PaymentStatus.AUTHORIZED
          && evidence.payment().captureMode() == CaptureMode.AUTOMATIC) {
        authorized = Optional.of(evidence.payment().id());
      }
    }
    CallbackStatus status =
        switch (verdict) {
          case APPLY -> CallbackStatus.APPLIED;
          case NO_OP -> CallbackStatus.NO_OP;
          case CONFLICT -> CallbackStatus.CONFLICT;
        };
    callbacks.settle(
        received.id(),
        status,
        sent.processorId(),
        sent.paymentId(),
        sent.id(),
        switch (status) {
          case APPLIED -> "applied as the outcome of " + callback.operation();
          case NO_OP -> "agrees with the recorded outcome";
          default -> "contradicts the recorded outcome; review needed";
        });
    if (status == CallbackStatus.CONFLICT) {
      log.warn(
          "Callback {} from processor {} reports {} for {} of payment {}, contradicting the"
              + " recorded outcome; kept for review without effect",
          received.id(),
          received.processorCode(),
          callback.outcome(),
          callback.operation(),
          sent.paymentId());
    }
    return new Processed(status, authorized);
  }

  private void captureIfAutomatic(PaymentId id) {
    try {
      service.captureAutomatically(id, HoldService.SYSTEM_PRINCIPAL);
    } catch (RuntimeException e) {
      log.warn(
          "Automatic capture of payment {} after its callback did not start; the capture job"
              + " retries it ({})",
          id,
          e.getClass().getSimpleName());
    }
  }

  private Instant now() {
    return clock.instant().truncatedTo(ChronoUnit.MICROS);
  }
}
