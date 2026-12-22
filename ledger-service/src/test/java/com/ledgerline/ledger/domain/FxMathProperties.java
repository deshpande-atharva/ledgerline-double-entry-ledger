package com.ledgerline.ledger.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.math.BigDecimal;
import java.math.BigInteger;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;
import net.jqwik.api.constraints.IntRange;
import net.jqwik.api.constraints.LongRange;
import net.jqwik.api.statistics.Statistics;

/**
 * The FX arithmetic agrees with a reference that works on integer fractions only: the exact target
 * is {@code numerator / denominator} and HALF_EVEN is decided from the integer remainder.
 */
class FxMathProperties {

  private static final BigInteger LONG_MAX = BigInteger.valueOf(Long.MAX_VALUE);

  @Property(tries = 2_000)
  void conversionMatchesTheIntegerFractionReference(
      @ForAll @LongRange(min = 1, max = 1_000_000_000_000_000L) long sourceMinor,
      @ForAll @IntRange(min = 0, max = 4) int sourceExponent,
      @ForAll @IntRange(min = 0, max = 4) int targetExponent,
      @ForAll("rates") BigDecimal rate) {
    int shift = targetExponent - sourceExponent;
    BigInteger numerator =
        BigInteger.valueOf(sourceMinor)
            .multiply(rate.unscaledValue())
            .multiply(BigInteger.TEN.pow(Math.max(shift, 0)));
    BigInteger denominator =
        BigInteger.TEN.pow(rate.scale()).multiply(BigInteger.TEN.pow(Math.max(-shift, 0)));
    BigInteger[] qr = numerator.divideAndRemainder(denominator);
    int half = qr[1].shiftLeft(1).compareTo(denominator);
    BigInteger expected =
        half > 0 || (half == 0 && qr[0].testBit(0)) ? qr[0].add(BigInteger.ONE) : qr[0];

    FxRate fxRate = new FxRate(rate);
    if (expected.signum() == 0) {
      Statistics.collect("too small");
      assertThatThrownBy(() -> FxMath.convert(sourceMinor, sourceExponent, targetExponent, fxRate))
          .isInstanceOfSatisfying(
              LedgerException.class,
              e -> assertThat(e.code()).isEqualTo(LedgerErrorCode.FX_AMOUNT_TOO_SMALL));
      return;
    }
    if (expected.compareTo(LONG_MAX) > 0) {
      Statistics.collect("overflow");
      assertThatThrownBy(() -> FxMath.convert(sourceMinor, sourceExponent, targetExponent, fxRate))
          .isInstanceOfSatisfying(
              LedgerException.class,
              e -> assertThat(e.code()).isEqualTo(LedgerErrorCode.AMOUNT_OVERFLOW));
      return;
    }
    Statistics.collect(half == 0 ? "converted, tie" : "converted");
    FxMath.Amounts amounts = FxMath.convert(sourceMinor, sourceExponent, targetExponent, fxRate);

    assertThat(amounts.targetMinor()).isEqualTo(expected.longValueExact());
    assertThat(times(amounts.unroundedTargetMinor(), denominator)).isEqualTo(numerator);
    assertThat(times(amounts.residualMinor(), denominator))
        .isEqualTo(numerator.subtract(expected.multiply(denominator)));
    assertThat(amounts.residualMinor().abs()).isLessThanOrEqualTo(new BigDecimal("0.5"));
  }

  @Provide
  Arbitrary<BigDecimal> rates() {
    return Combinators.combine(
            Arbitraries.longs().between(1, 999_999_999_999L), Arbitraries.integers().between(0, 12))
        .as((unscaled, scale) -> BigDecimal.valueOf(unscaled, scale))
        .filter(r -> r.compareTo(new BigDecimal("1e9")) < 0);
  }

  private static BigInteger times(BigDecimal value, BigInteger denominator) {
    BigDecimal product = value.multiply(new BigDecimal(denominator));
    return product.toBigIntegerExact();
  }
}
