package com.ledgerline.ledger.application;

/** A posting kept failing with lock or serialization errors after every allowed attempt. */
public class TransientPostingFailureException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  private final String sqlState;
  private final int attempts;

  public TransientPostingFailureException(String sqlState, int attempts, Throwable cause) {
    super("Posting failed with SQLSTATE " + sqlState + " after " + attempts + " attempts", cause);
    this.sqlState = sqlState;
    this.attempts = attempts;
  }

  public String sqlState() {
    return sqlState;
  }

  public int attempts() {
    return attempts;
  }
}
