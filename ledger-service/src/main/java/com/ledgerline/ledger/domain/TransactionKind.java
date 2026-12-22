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
  FX_CONVERSION;

  public boolean directlyPostable() {
    return this == STANDARD || this == ADJUSTMENT;
  }
}
