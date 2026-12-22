package com.ledgerline.shared.money;

/** A decimal amount string was malformed or more precise than its currency allows. */
public class InvalidAmountFormatException extends IllegalArgumentException {

  private static final long serialVersionUID = 1L;

  public InvalidAmountFormatException(String message) {
    super(message);
  }
}
