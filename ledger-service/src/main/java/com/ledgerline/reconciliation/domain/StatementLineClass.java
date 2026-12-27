package com.ledgerline.reconciliation.domain;

import java.util.Optional;

/**
 * The classification of a bank statement line. Only the three MATCHED classes post: one transaction
 * per line, moving bank cash by exactly the line's amount.
 */
public enum StatementLineClass {
  DEPOSIT_MATCHED,
  PAYOUT_MATCHED,
  FEE_MATCHED,
  DEPOSIT_AMOUNT_MISMATCH,
  DEPOSIT_SPLIT,
  PAYOUT_AMOUNT_MISMATCH,
  PAYOUT_NOT_PAID,
  UNEXPECTED_CREDIT,
  UNEXPECTED_DEBIT,
  UNEXPLAINED_FEE,
  DUPLICATE_LINE,
  AMBIGUOUS_MATCH;

  public boolean posts() {
    return this == DEPOSIT_MATCHED || this == PAYOUT_MATCHED || this == FEE_MATCHED;
  }

  public Optional<BreakKind> breakKind() {
    return posts() ? Optional.empty() : Optional.of(BreakKind.valueOf(name()));
  }
}
