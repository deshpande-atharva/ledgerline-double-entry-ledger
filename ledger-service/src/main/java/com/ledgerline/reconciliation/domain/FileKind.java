package com.ledgerline.reconciliation.domain;

/** The kinds of inbound file Ledgerline reconciles. */
public enum FileKind {
  /** A processor's settlement report: the items it settled for one date and currency. */
  SETTLEMENT_REPORT,
  /** A bank's payout status file: the outcome of each payout of one payout instruction file. */
  PAYOUT_STATUS,
  /** A bank statement: the movements of one bank account and currency on one date. */
  BANK_STATEMENT
}
