package com.ledgerline.ledger.domain;

import java.util.regex.Pattern;

/**
 * A client-chosen key that makes a mutating request safe to retry: 1 to 255 visible ASCII
 * characters.
 */
public record IdempotencyKey(String value) {

  public static final int MAX_LENGTH = 255;

  private static final Pattern FORMAT = Pattern.compile("[\\x21-\\x7E]{1," + MAX_LENGTH + "}");

  public IdempotencyKey {
    if (value == null || !FORMAT.matcher(value).matches()) {
      throw new IllegalArgumentException(
          "Idempotency key must be 1 to " + MAX_LENGTH + " visible ASCII characters");
    }
  }

  public static boolean isValid(String value) {
    return value != null && FORMAT.matcher(value).matches();
  }

  @Override
  public String toString() {
    return value;
  }
}
