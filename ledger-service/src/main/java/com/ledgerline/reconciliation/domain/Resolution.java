package com.ledgerline.reconciliation.domain;

/**
 * How a break was resolved. AUTO_TIMING and MATCHED_LATER are recorded by reconciliation itself;
 * the others by an operator. WRITTEN_OFF links a posted ADJUSTMENT of bank cash and applies only to
 * bank statement breaks.
 */
public enum Resolution {
  AUTO_TIMING,
  MATCHED_LATER,
  WRITTEN_OFF,
  EXTERNAL_FIX,
  FALSE_POSITIVE;

  public boolean manual() {
    return this == WRITTEN_OFF || this == EXTERNAL_FIX || this == FALSE_POSITIVE;
  }
}
