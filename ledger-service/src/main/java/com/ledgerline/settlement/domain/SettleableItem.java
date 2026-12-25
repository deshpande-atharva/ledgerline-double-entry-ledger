package com.ledgerline.settlement.domain;

import java.time.Instant;
import java.util.UUID;

/**
 * A confirmed card capture or successful refund not yet in any settlement batch. {@code sourceId}
 * is the payment for a capture and the refund for a refund; {@code grossMinor} is negative for a
 * refund. Items are read in ({@code recordedAt}, {@code sourceTransactionId}) order.
 */
public record SettleableItem(
    SettlementItemKind kind,
    UUID sourceId,
    UUID sourceTransactionId,
    long grossMinor,
    Instant recordedAt) {}
