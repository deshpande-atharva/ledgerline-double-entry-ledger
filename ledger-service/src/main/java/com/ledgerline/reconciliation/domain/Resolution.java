package com.ledgerline.reconciliation.domain;

/**
 * How a break was resolved. AUTO_TIMING and MATCHED_LATER are recorded by reconciliation itself.
 * EXTERNAL_FIX and FALSE_POSITIVE are recorded by an operator. WRITTEN_OFF and MATCHED_MANUALLY are
 * recorded only by executing an approved approval request: WRITTEN_OFF links a posted ADJUSTMENT of
 * bank cash on a bank statement break, MATCHED_MANUALLY matches the line of an AMBIGUOUS_MATCH
 * break to one of its candidates.
 */
public enum Resolution {
  AUTO_TIMING,
  MATCHED_LATER,
  WRITTEN_OFF,
  EXTERNAL_FIX,
  FALSE_POSITIVE,
  MATCHED_MANUALLY;

  public boolean manual() {
    return this == WRITTEN_OFF
        || this == EXTERNAL_FIX
        || this == FALSE_POSITIVE
        || this == MATCHED_MANUALLY;
  }

  /** Whether only an executed approval request records this resolution. */
  public boolean approvalRequired() {
    return this == WRITTEN_OFF || this == MATCHED_MANUALLY;
  }
}
