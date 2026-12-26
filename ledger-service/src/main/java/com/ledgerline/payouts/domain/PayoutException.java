package com.ledgerline.payouts.domain;

/** A payout rule was violated. */
public class PayoutException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  private final PayoutErrorCode code;

  public PayoutException(PayoutErrorCode code, String message) {
    super(message);
    this.code = code;
  }

  public PayoutErrorCode code() {
    return code;
  }
}
