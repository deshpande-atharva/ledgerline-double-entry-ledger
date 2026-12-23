package com.ledgerline.payments.domain;

import java.time.Instant;
import java.util.Optional;

/** One request to a processor about a payment, and its outcome once known. */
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
    Optional<Long> latencyMillis) {}
