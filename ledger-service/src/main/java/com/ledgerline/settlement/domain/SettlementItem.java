package com.ledgerline.settlement.domain;

import java.time.Instant;
import java.util.UUID;

/**
 * An item of a settlement batch. {@code late} marks an item whose own settlement date is earlier
 * than its batch's.
 */
public record SettlementItem(
    UUID id,
    UUID batchId,
    SettlementItemKind kind,
    UUID sourceId,
    UUID sourceTransactionId,
    long grossMinor,
    long processorFeeMinor,
    long netMinor,
    Instant recordedAt,
    boolean late,
    Instant createdAt) {

  /** An item to be assigned: the settleable item priced by the fee schedule. */
  public static SettlementItem assign(SettleableItem item, long processorFeeMinor, boolean late) {
    return new SettlementItem(
        UUID.randomUUID(),
        null,
        item.kind(),
        item.sourceId(),
        item.sourceTransactionId(),
        item.grossMinor(),
        processorFeeMinor,
        Math.subtractExact(item.grossMinor(), processorFeeMinor),
        item.recordedAt(),
        late,
        null);
  }
}
