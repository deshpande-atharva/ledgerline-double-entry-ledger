package com.ledgerline.ledger.domain;

/**
 * Why a transaction exists. Immutable once written. Only {@link #STANDARD} and {@link #ADJUSTMENT}
 * can be posted directly; the other kinds are created by their own operations.
 */
public enum TransactionKind {
  STANDARD,
  HOLD_AUTHORIZATION,
  HOLD_CAPTURE,
  REVERSAL,
  ADJUSTMENT,
  FX_CONVERSION,
  /** A card payment capture: processor receivable to merchant payable and fee revenue. */
  PAYMENT_CAPTURE,
  /** The fee of a wallet payment capture: merchant payable to fee revenue. */
  PAYMENT_FEE,
  /** A confirmed refund: merchant payable to processor receivable or customer wallet. */
  REFUND,
  /**
   * A closed settlement batch: processor receivable to settlement clearing and processor fee
   * expense. Never reversible.
   */
  SETTLEMENT,
  /** A merchant payout: merchant payable to payouts in transit. Never reversible. */
  PAYOUT,
  /** A canceled or returned payout: the mirror of its PAYOUT. Never reversible. */
  PAYOUT_REVERSAL;

  public boolean directlyPostable() {
    return this == STANDARD || this == ADJUSTMENT;
  }
}
