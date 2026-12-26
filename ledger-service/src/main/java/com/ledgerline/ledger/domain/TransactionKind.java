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
  PAYOUT_REVERSAL,
  /**
   * A processor deposit matched to a closed settlement batch: bank cash and settlement clearing.
   * Never reversible.
   */
  BANK_DEPOSIT,
  /**
   * A payout debit matched to a PAID payout: payouts in transit and bank cash. Never reversible.
   */
  PAYOUT_CLEARED,
  /** A bank fee line matched by a fee rule: bank fee expense and bank cash. Never reversible. */
  BANK_FEE;

  public boolean bankReconciliation() {
    return this == BANK_DEPOSIT || this == PAYOUT_CLEARED || this == BANK_FEE;
  }

  public boolean directlyPostable() {
    return this == STANDARD || this == ADJUSTMENT;
  }
}
