package com.ledgerline.payouts.domain;

import java.time.Instant;
import java.util.Objects;
import java.util.UUID;

/**
 * A source transaction that moved a merchant's payable and is in no active payout: the signed
 * amount it moved there (captures positive; fees and refunds negative), whether it came from a card
 * or a wallet payment, and when it took effect.
 */
public record PayableItem(
    UUID sourceTransactionId,
    Movement movement,
    boolean card,
    long merchantAmountMinor,
    Instant effectiveAt) {

  public PayableItem {
    Objects.requireNonNull(sourceTransactionId, "sourceTransactionId");
    Objects.requireNonNull(movement, "movement");
    Objects.requireNonNull(effectiveAt, "effectiveAt");
    if (merchantAmountMinor == 0) {
      throw new IllegalArgumentException("a payable item moves a non-zero amount");
    }
  }
}
