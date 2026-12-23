package com.ledgerline.payments.domain;

import java.util.Objects;

/** A payment rule violation, identified by a stable code. */
public class PaymentException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  private final PaymentErrorCode code;

  public PaymentException(PaymentErrorCode code, String message) {
    super(message);
    this.code = Objects.requireNonNull(code, "code");
  }

  public PaymentErrorCode code() {
    return code;
  }
}
