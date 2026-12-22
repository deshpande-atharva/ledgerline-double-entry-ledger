package com.ledgerline.ledger.domain;

import java.math.BigDecimal;
import java.util.Objects;
import java.util.regex.Pattern;

/**
 * A conversion rate: target currency units per one source currency unit. Positive, below 10^9, with
 * at most {@value #MAX_FRACTION_DIGITS} fractional digits, written as a plain decimal.
 */
public record FxRate(BigDecimal value) {

  public static final int MAX_FRACTION_DIGITS = 12;

  private static final Pattern FORMAT = Pattern.compile("(0|[1-9][0-9]{0,8})(\\.[0-9]{1,12})?");
  private static final BigDecimal UPPER_BOUND = new BigDecimal("1e9");

  public FxRate {
    Objects.requireNonNull(value, "value");
    if (value.signum() <= 0
        || value.compareTo(UPPER_BOUND) >= 0
        || value.scale() > MAX_FRACTION_DIGITS) {
      throw invalid("rate must be positive, below 1000000000, with at most 12 fractional digits");
    }
  }

  /** Parses a plain decimal such as {@code 1.0845}; signs, exponents and zero are rejected. */
  public static FxRate parse(String text) {
    if (text == null || !FORMAT.matcher(text).matches()) {
      throw invalid(
          "rate must be a plain positive decimal with at most 9 integer and 12 fractional digits");
    }
    return new FxRate(new BigDecimal(text));
  }

  @Override
  public String toString() {
    return value.toPlainString();
  }

  private static LedgerException invalid(String message) {
    return new LedgerException(LedgerErrorCode.FX_INVALID_RATE, message);
  }
}
