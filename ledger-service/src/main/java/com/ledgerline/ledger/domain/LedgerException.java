package com.ledgerline.ledger.domain;

import java.util.Objects;

/** A ledger operation was rejected. The code identifies the rule that was violated. */
public class LedgerException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  private final LedgerErrorCode code;

  public LedgerException(LedgerErrorCode code, String message) {
    super(code + ": " + message);
    this.code = Objects.requireNonNull(code, "code");
  }

  public LedgerException(LedgerErrorCode code, String message, Throwable cause) {
    super(code + ": " + message, cause);
    this.code = Objects.requireNonNull(code, "code");
  }

  public LedgerErrorCode code() {
    return code;
  }
}
