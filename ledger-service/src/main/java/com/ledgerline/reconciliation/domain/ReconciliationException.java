package com.ledgerline.reconciliation.domain;

/** A reconciliation rule was violated. */
public class ReconciliationException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  private final ReconciliationErrorCode code;

  public ReconciliationException(ReconciliationErrorCode code, String message) {
    super(message);
    this.code = code;
  }

  public ReconciliationErrorCode code() {
    return code;
  }
}
