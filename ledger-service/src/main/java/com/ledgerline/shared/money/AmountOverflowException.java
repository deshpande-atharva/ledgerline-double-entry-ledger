package com.ledgerline.shared.money;

/** An amount computation or parse exceeded the range of a signed 64-bit minor-unit count. */
public class AmountOverflowException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  public AmountOverflowException(String message) {
    super(message);
  }
}
