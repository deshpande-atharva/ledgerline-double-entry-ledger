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
  PROCESSOR_FEE_EXPENSE,
  /**
   * The credit-normal liability that merchant payouts wait in from creation until the bank
   * statement confirms the cash left; never negative.
   */
  PAYOUTS_IN_TRANSIT,
  /** The debit-normal asset holding cash at the settlement bank, moved only by matched lines. */
  BANK_CASH,
  /** The debit-normal expense account that matched bank fee lines are posted to. */
  BANK_FEE_EXPENSE
}
