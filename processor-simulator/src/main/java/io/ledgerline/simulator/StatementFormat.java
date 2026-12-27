package io.ledgerline.simulator;

/** The file formats a simulated bank statement is written in. */
public enum StatementFormat {
  /** The CSV format {@code LLBANKSTMT-1}. */
  LLBANKSTMT,
  /** An ISO 20022 bank-to-customer statement, camt.053.001.08, within Ledgerline's subset. */
  CAMT_053;

  public static StatementFormat parse(String value) {
    return switch (value) {
      case "LLBANKSTMT-1", "LLBANKSTMT" -> LLBANKSTMT;
      case "camt.053.001.08", "CAMT_053" -> CAMT_053;
      default -> throw new IllegalArgumentException("unknown statement format " + value);
    };
  }
}
