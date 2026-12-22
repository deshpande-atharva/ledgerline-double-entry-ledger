package com.ledgerline.shared.money;

import java.util.Objects;
import java.util.regex.Pattern;

/** An ISO 4217 alphabetic currency code. Whether the code is supported is decided elsewhere. */
public record CurrencyCode(String value) implements Comparable<CurrencyCode> {

  private static final Pattern FORMAT = Pattern.compile("[A-Z]{3}");

  public CurrencyCode {
    Objects.requireNonNull(value, "value");
    if (!FORMAT.matcher(value).matches()) {
      throw new IllegalArgumentException("Currency code must be three uppercase letters: " + value);
    }
  }

  public static CurrencyCode of(String value) {
    return new CurrencyCode(value);
  }

  @Override
  public int compareTo(CurrencyCode other) {
    return value.compareTo(other.value);
  }

  @Override
  public String toString() {
    return value;
  }
}
