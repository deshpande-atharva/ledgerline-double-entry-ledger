package com.ledgerline.ledger.domain;

/** A role an account plays for the ledger itself, at most one account per currency and ledger. */
public enum SystemRole {
  FX_POSITION,
  /** The credit-normal revenue account that payment fees are posted to. */
  FEE_REVENUE
}
