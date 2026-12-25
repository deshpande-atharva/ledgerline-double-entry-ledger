package com.ledgerline.ledger.domain;

/** A role an account plays for the ledger itself, at most one account per currency and ledger. */
public enum SystemRole {
  FX_POSITION,
  /** The credit-normal revenue account that payment fees are posted to. */
  FEE_REVENUE,
  /**
   * The debit-normal asset that settled card money waits in until the bank statement confirms it.
   */
  SETTLEMENT_CLEARING,
  /** The debit-normal expense account that processor fees withheld at settlement are posted to. */
  PROCESSOR_FEE_EXPENSE
}
