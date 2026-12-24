package com.ledgerline.payments.domain;

import java.time.Instant;
import java.util.Optional;

/**
 * One request to a processor about a payment, and its outcome once known. Refund requests carry the
 * refund they belong to.
 */
public record Attempt(
    AttemptId id,
    PaymentId paymentId,
    ProcessorId processorId,
    PaymentOperation operation,
    AttemptKind kind,
    String processorKey,
    int attemptNo,
    Optional<Long> amountMinor,
    Instant sentAt,
    Optional<Instant> completedAt,
    AttemptOutcome outcome,
    Optional<Integer> httpStatus,
    Optional<String> errorClass,
    Optional<Long> latencyMillis,
    Optional<RefundId> refundId) {

  public Attempt(
      AttemptId id,
      PaymentId paymentId,
      ProcessorId processorId,
      PaymentOperation operation,
      AttemptKind kind,
      String processorKey,
      int attemptNo,
      Optional<Long> amountMinor,
      Instant sentAt,
      Optional<Instant> completedAt,
      AttemptOutcome outcome,
      Optional<Integer> httpStatus,
      Optional<String> errorClass,
      Optional<Long> latencyMillis) {
    this(
        id,
        paymentId,
        processorId,
        operation,
        kind,
        processorKey,
        attemptNo,
        amountMinor,
        sentAt,
        completedAt,
        outcome,
        httpStatus,
        errorClass,
        latencyMillis,
        Optional.empty());
  }
}
