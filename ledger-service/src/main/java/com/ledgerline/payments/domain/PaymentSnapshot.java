package com.ledgerline.payments.domain;

import java.util.Optional;
import java.util.UUID;

/** A payment's current status and amounts, as recorded in the database. */
public record PaymentSnapshot(
    UUID paymentId,
    UUID merchantId,
    PaymentStatus status,
    Optional<Long> capturedAmountMinor,
    Optional<Long> feeMinor,
    long refundedMinor) {}
