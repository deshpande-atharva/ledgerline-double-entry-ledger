package io.ledgerline.simulator;

/** A discrepancy the simulated bank plants in a statement, recorded in its label file. */
public enum BankDiscrepancy {
  /** A processor deposit is left out of every statement. */
  MISSING_DEPOSIT(Subject.DEPOSIT),
  /** A processor deposit is credited with another amount. */
  DEPOSIT_AMOUNT_MISMATCH(Subject.DEPOSIT),
  /** A processor deposit is credited in two lines that add up to it. */
  SPLIT_DEPOSIT(Subject.DEPOSIT),
  /** A processor deposit is credited on the next business day's statement. */
  LATE_DEPOSIT(Subject.DEPOSIT),
  /** A credit nobody expects is booked after a processor deposit. */
  UNKNOWN_CREDIT(Subject.DEPOSIT),
  /** A paid payout's debit is left out of every statement. */
  MISSING_PAYOUT_DEBIT(Subject.PAYOUT),
  /** A paid payout is debited with another amount. */
  PAYOUT_DEBIT_AMOUNT_MISMATCH(Subject.PAYOUT),
  /** A deposit or payout line is booked twice under one bank reference. */
  DUPLICATE_LINE(Subject.ANY),
  /** A fee no fee agreement covers is charged after a payout debit. */
  UNEXPLAINED_FEE(Subject.PAYOUT);

  /** What a discrepancy applies to. */
  public enum Subject {
    DEPOSIT,
    PAYOUT,
    ANY
  }

  private final Subject subject;

  BankDiscrepancy(Subject subject) {
    this.subject = subject;
  }

  public boolean appliesTo(Subject kind) {
    return subject == Subject.ANY || subject == kind;
  }
}
