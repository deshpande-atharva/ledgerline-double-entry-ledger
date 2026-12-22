package com.ledgerline.shared.money;

/** An operation combined amounts in different currencies. */
public class CurrencyMismatchException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  public CurrencyMismatchException(CurrencyCode expected, CurrencyCode actual) {
    super("Currency mismatch: expected " + expected + " but was " + actual);
  }
}
