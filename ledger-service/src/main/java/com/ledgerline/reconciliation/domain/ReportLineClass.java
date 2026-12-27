package com.ledgerline.reconciliation.domain;

import java.util.Optional;

/** The classification of a settlement report line. */
public enum ReportLineClass {
  MATCHED,
  UNEXPECTED_IN_REPORT,
  DUPLICATE_IN_REPORT,
  AMOUNT_MISMATCH,
  FEE_MISMATCH,
  CURRENCY_MISMATCH,
  TIMING,
  AMBIGUOUS_MATCH;

  /** Whether a line of this class claims its settlement item, so no other line can. */
  public boolean claimsItem() {
    return this != UNEXPECTED_IN_REPORT && this != DUPLICATE_IN_REPORT && this != AMBIGUOUS_MATCH;
  }

  public Optional<BreakKind> breakKind() {
    return this == MATCHED ? Optional.empty() : Optional.of(BreakKind.valueOf(name()));
  }
}
