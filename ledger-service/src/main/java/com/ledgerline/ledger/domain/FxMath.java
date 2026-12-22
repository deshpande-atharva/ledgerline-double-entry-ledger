package com.ledgerline.ledger.domain;

import java.math.BigDecimal;
import java.math.RoundingMode;

/** Exact FX arithmetic in minor units. */
public final class FxMath {

  public static final RoundingMode ROUNDING = RoundingMode.HALF_EVEN;

  private FxMath() {}

  /**
   * The result of converting a source amount: the exact target amount in target minor units, the
   * target amount rounded HALF_EVEN to a whole minor unit, and the residual {@code unrounded -
   * rounded}, whose magnitude is at most one half.
   */
  public record Amounts(
      BigDecimal unroundedTargetMinor, long targetMinor, BigDecimal residualMinor) {}

  /**
   * Converts {@code sourceMinor} minor units of a currency with exponent {@code sourceExponent}
   * into minor units of a currency with exponent {@code targetExponent}: {@code sourceMinor * rate
   * * 10^(targetExponent - sourceExponent)}, computed exactly.
   *
   * @throws LedgerException INVALID_AMOUNT if the source amount is not positive,
   *     FX_AMOUNT_TOO_SMALL if the target rounds to zero, AMOUNT_OVERFLOW if it does not fit a long
   */
  public static Amounts convert(
      long sourceMinor, int sourceExponent, int targetExponent, FxRate rate) {
    if (sourceMinor <= 0) {
      throw new LedgerException(LedgerErrorCode.INVALID_AMOUNT, "source amount must be positive");
    }
    BigDecimal unrounded =
        plain(
            BigDecimal.valueOf(sourceMinor)
                .multiply(rate.value())
                .scaleByPowerOfTen(targetExponent - sourceExponent));
    BigDecimal rounded = unrounded.setScale(0, ROUNDING);
    if (rounded.signum() == 0) {
      throw new LedgerException(
          LedgerErrorCode.FX_AMOUNT_TOO_SMALL,
          "the converted amount " + unrounded.toPlainString() + " rounds to zero minor units");
    }
    long targetMinor;
    try {
      targetMinor = rounded.longValueExact();
    } catch (ArithmeticException e) {
      throw new LedgerException(
          LedgerErrorCode.AMOUNT_OVERFLOW,
          "the converted amount " + rounded.toPlainString() + " exceeds the supported range");
    }
    return new Amounts(unrounded, targetMinor, plain(unrounded.subtract(rounded)));
  }

  private static BigDecimal plain(BigDecimal value) {
    return value.scale() < 0 ? value.setScale(0) : value;
  }
}
