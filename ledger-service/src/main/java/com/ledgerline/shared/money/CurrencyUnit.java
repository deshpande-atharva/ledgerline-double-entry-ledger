package com.ledgerline.shared.money;

import java.util.Objects;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/** A currency together with its minor-unit exponent (2 for USD, 0 for JPY, 3 for KWD). */
public record CurrencyUnit(CurrencyCode code, int minorUnitExponent) {

  public static final int MAX_EXPONENT = 4;

  private static final Pattern DECIMAL = Pattern.compile("(-?)(0|[1-9][0-9]*)(?:\\.([0-9]+))?");

  public CurrencyUnit {
    Objects.requireNonNull(code, "code");
    if (minorUnitExponent < 0 || minorUnitExponent > MAX_EXPONENT) {
      throw new IllegalArgumentException(
          "Minor unit exponent must be between 0 and " + MAX_EXPONENT + ": " + minorUnitExponent);
    }
  }

  /**
   * Parses a plain decimal string such as {@code "12.30"} into minor units. Precision beyond the
   * currency's exponent is rejected rather than rounded, even when the extra digits are zero.
   */
  public Money parse(String decimal) {
    Objects.requireNonNull(decimal, "decimal");
    Matcher m = DECIMAL.matcher(decimal);
    if (!m.matches()) {
      throw new InvalidAmountFormatException("Not a plain decimal amount: '" + decimal + "'");
    }
    String fraction = m.group(3) == null ? "" : m.group(3);
    if (fraction.length() > minorUnitExponent) {
      throw new InvalidAmountFormatException(
          "Amount '%s' has %d fraction digits; %s allows at most %d"
              .formatted(decimal, fraction.length(), code, minorUnitExponent));
    }
    String digits = m.group(2) + fraction + "0".repeat(minorUnitExponent - fraction.length());
    long magnitude;
    try {
      magnitude = Long.parseLong(digits);
    } catch (NumberFormatException e) {
      throw new AmountOverflowException("Amount '" + decimal + "' exceeds the supported range");
    }
    return new Money(m.group(1).isEmpty() ? magnitude : -magnitude, code);
  }

  /**
   * Formats minor units as a plain decimal string with exactly {@code minorUnitExponent} digits.
   */
  public String format(Money money) {
    if (!money.currency().equals(code)) {
      throw new CurrencyMismatchException(code, money.currency());
    }
    String digits = Long.toString(Math.absExact(money.amountMinor()));
    if (minorUnitExponent > 0) {
      digits = "0".repeat(Math.max(0, minorUnitExponent + 1 - digits.length())) + digits;
      int point = digits.length() - minorUnitExponent;
      digits = digits.substring(0, point) + "." + digits.substring(point);
    }
    return money.amountMinor() < 0 ? "-" + digits : digits;
  }
}
