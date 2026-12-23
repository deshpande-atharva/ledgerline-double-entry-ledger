package com.ledgerline.payments.domain;

import com.ledgerline.ledger.domain.PrincipalId;
import java.time.Instant;
import java.util.Optional;
import java.util.UUID;

/** One entry of a payment's timeline: a status change, its cause and who caused it. */
public record PaymentEvent(
    UUID id,
    PaymentId paymentId,
    int seq,
    Optional<PaymentStatus> fromStatus,
    PaymentStatus toStatus,
    String cause,
    Optional<AttemptId> attemptId,
    PrincipalId principal,
    Instant recordedAt) {}
