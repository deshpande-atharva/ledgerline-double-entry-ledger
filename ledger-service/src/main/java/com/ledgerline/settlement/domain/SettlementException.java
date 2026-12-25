package com.ledgerline.settlement.domain;

/** A settlement rule was violated. */
public class SettlementException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  private final SettlementErrorCode code;

  public SettlementException(SettlementErrorCode code, String message) {
    super(message);
    this.code = code;
  }

  public SettlementErrorCode code() {
    return code;
  }
}
