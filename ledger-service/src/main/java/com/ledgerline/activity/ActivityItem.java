package com.ledgerline.activity;

import java.time.Instant;
import java.util.Optional;
import java.util.UUID;

/** One projected payment event of a merchant. Amounts are minor units of {@code currency}. */
public record ActivityItem(
    UUID eventId,
    UUID merchantId,
    UUID ledgerId,
    UUID paymentId,
    long aggregateVersion,
    String eventType,
    Optional<UUID> refundId,
    Optional<String> refundStatus,
    Optional<String> fromStatus,
    String status,
    String cause,
    String method,
    long amountMinor,
    Optional<Long> capturedAmountMinor,
    Optional<Long> feeMinor,
    Optional<Long> refundAmountMinor,
    long refundedMinor,
    String currency,
    Instant occurredAt) {}
