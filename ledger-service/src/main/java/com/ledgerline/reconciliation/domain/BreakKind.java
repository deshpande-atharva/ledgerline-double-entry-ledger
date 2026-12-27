package com.ledgerline.reconciliation.domain;

import java.util.EnumSet;
import java.util.Set;

/** The kinds of reconciliation break, each belonging to one file kind. */
public enum BreakKind {
  MISSING_IN_REPORT(FileKind.SETTLEMENT_REPORT),
  UNEXPECTED_IN_REPORT(FileKind.SETTLEMENT_REPORT),
  DUPLICATE_IN_REPORT(FileKind.SETTLEMENT_REPORT),
  AMOUNT_MISMATCH(FileKind.SETTLEMENT_REPORT, FileKind.PAYOUT_STATUS),
  FEE_MISMATCH(FileKind.SETTLEMENT_REPORT),
  CURRENCY_MISMATCH(FileKind.SETTLEMENT_REPORT),
  TIMING(FileKind.SETTLEMENT_REPORT),
  MISSING_IN_STATUS(FileKind.PAYOUT_STATUS),
  UNEXPECTED_IN_STATUS(FileKind.PAYOUT_STATUS),
  DUPLICATE_IN_STATUS(FileKind.PAYOUT_STATUS),
  OUTCOME_CONFLICT(FileKind.PAYOUT_STATUS),
  MISSING_DEPOSIT(FileKind.BANK_STATEMENT),
  DEPOSIT_AMOUNT_MISMATCH(FileKind.BANK_STATEMENT),
  DEPOSIT_SPLIT(FileKind.BANK_STATEMENT),
  MISSING_PAYOUT_DEBIT(FileKind.BANK_STATEMENT),
  PAYOUT_AMOUNT_MISMATCH(FileKind.BANK_STATEMENT),
  PAYOUT_NOT_PAID(FileKind.BANK_STATEMENT),
  UNEXPECTED_CREDIT(FileKind.BANK_STATEMENT),
  UNEXPECTED_DEBIT(FileKind.BANK_STATEMENT),
  UNEXPLAINED_FEE(FileKind.BANK_STATEMENT),
  DUPLICATE_LINE(FileKind.BANK_STATEMENT),
  CASH_BALANCE_DIFFERENCE(FileKind.BANK_STATEMENT),
  AMBIGUOUS_MATCH(FileKind.SETTLEMENT_REPORT, FileKind.BANK_STATEMENT);

  private final Set<FileKind> fileKinds;

  BreakKind(FileKind first, FileKind... more) {
    this.fileKinds = EnumSet.of(first, more);
  }

  /** Whether a break of this kind can come from a file of {@code kind}. */
  public boolean belongsTo(FileKind kind) {
    return fileKinds.contains(kind);
  }

  /** A difference between the bank's cash and the ledger's is reviewed with high urgency. */
  public boolean high() {
    return this == CASH_BALANCE_DIFFERENCE;
  }
}
