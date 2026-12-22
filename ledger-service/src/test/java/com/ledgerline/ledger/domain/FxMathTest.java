package com.ledgerline.ledger.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.math.BigDecimal;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.CsvSource;
import org.junit.jupiter.params.provider.ValueSource;

class FxMathTest {

  @ParameterizedTest(name = "{0} minor, exp {1} -> {2}, rate {3}")
  @CsvSource({
    "10000, 2, 0, 151.2345, 15123.45, 15123, 0.45",
    "1234, 0, 3, 0.0020315, 2506.871, 2507, -0.129",
    "12345, 2, 2, 0.9213, 11373.4485, 11373, 0.4485",
    "1000, 3, 2, 3.2567, 325.67, 326, -0.33",
    "1, 4, 0, 250000, 25, 25, 0",
    "7, 0, 4, 0.000000000001, 0.00000007, , "
  })
  void convertsExactlyAcrossExponentPairs(
      long source,
      int sourceExponent,
      int targetExponent,
      String rate,
      String unrounded,
      Long target,
      String residual) {
    if (target == null) {
      assertThatThrownBy(() -> convert(source, sourceExponent, targetExponent, rate))
          .isInstanceOfSatisfying(
              LedgerException.class,
              e -> assertThat(e.code()).isEqualTo(LedgerErrorCode.FX_AMOUNT_TOO_SMALL));
      return;
    }
    FxMath.Amounts amounts = convert(source, sourceExponent, targetExponent, rate);

    assertThat(amounts.unroundedTargetMinor()).isEqualByComparingTo(unrounded);
    assertThat(amounts.targetMinor()).isEqualTo(target);
    assertThat(amounts.residualMinor()).isEqualByComparingTo(residual);
  }

  @ParameterizedTest(name = "{0} x 0.1 = {0}/10 rounds to {1}")
  @CsvSource({
    "25, 2, 0.5",
    "35, 4, -0.5",
    "15, 2, -0.5",
    "45, 4, 0.5",
    "26, 3, -0.4",
    "24, 2, 0.4"
  })
  void tiesRoundToTheEvenNeighbour(long source, long target, String residual) {
    FxMath.Amounts amounts = convert(source, 2, 2, "0.1");

    assertThat(amounts.targetMinor()).isEqualTo(target);
    assertThat(amounts.residualMinor()).isEqualByComparingTo(residual);
  }

  @Test
  void aTieAtOneHalfRoundsToZeroAndIsTooSmall() {
    assertThatThrownBy(() -> convert(5, 2, 2, "0.1"))
        .isInstanceOfSatisfying(
            LedgerException.class,
            e -> assertThat(e.code()).isEqualTo(LedgerErrorCode.FX_AMOUNT_TOO_SMALL));
  }

  @Test
  void amountsRoundingToZeroAreTooSmall() {
    assertThatThrownBy(() -> convert(1, 2, 2, "0.001"))
        .isInstanceOfSatisfying(
            LedgerException.class,
            e -> assertThat(e.code()).isEqualTo(LedgerErrorCode.FX_AMOUNT_TOO_SMALL));
  }

  @Test
  void theLargestRepresentableTargetIsAccepted() {
    assertThat(convert(Long.MAX_VALUE, 2, 2, "1").targetMinor()).isEqualTo(Long.MAX_VALUE);
    FxMath.Amounts scaledDown = convert(Long.MAX_VALUE, 3, 2, "1");
    assertThat(scaledDown.unroundedTargetMinor()).isEqualByComparingTo("922337203685477580.7");
    assertThat(scaledDown.targetMinor()).isEqualTo(922_337_203_685_477_581L);
    assertThat(scaledDown.residualMinor()).isEqualByComparingTo("-0.3");
  }

  @Test
  void targetsBeyondTheLongRangeOverflow() {
    assertThatThrownBy(() -> convert(Long.MAX_VALUE, 2, 2, "2"))
        .isInstanceOfSatisfying(
            LedgerException.class,
            e -> assertThat(e.code()).isEqualTo(LedgerErrorCode.AMOUNT_OVERFLOW));
    assertThatThrownBy(() -> convert(Long.MAX_VALUE / 1000 + 1, 0, 3, "1"))
        .isInstanceOfSatisfying(
            LedgerException.class,
            e -> assertThat(e.code()).isEqualTo(LedgerErrorCode.AMOUNT_OVERFLOW));
    assertThat(convert(Long.MAX_VALUE / 1000, 0, 3, "1").targetMinor())
        .isEqualTo(Long.MAX_VALUE / 1000 * 1000);
  }

  @Test
  void nonPositiveSourceAmountsAreInvalid() {
    assertThatThrownBy(() -> convert(0, 2, 2, "1"))
        .isInstanceOfSatisfying(
            LedgerException.class,
            e -> assertThat(e.code()).isEqualTo(LedgerErrorCode.INVALID_AMOUNT));
  }

  @ParameterizedTest
  @ValueSource(
      strings = {
        "0",
        "0.0",
        "0.000000000000",
        "-1",
        "+1",
        "-0.5",
        "1e3",
        "1E-2",
        "1.0000000000001",
        "",
        " 1",
        "1 ",
        "1,5",
        "01.5",
        ".5",
        "5.",
        "1000000000",
        "NaN",
        "Infinity",
        "0x10"
      })
  void invalidRatesAreRejected(String text) {
    assertThatThrownBy(() -> FxRate.parse(text))
        .isInstanceOfSatisfying(
            LedgerException.class,
            e -> assertThat(e.code()).isEqualTo(LedgerErrorCode.FX_INVALID_RATE));
  }

  @Test
  void nullRateIsRejected() {
    assertThatThrownBy(() -> FxRate.parse(null))
        .isInstanceOfSatisfying(
            LedgerException.class,
            e -> assertThat(e.code()).isEqualTo(LedgerErrorCode.FX_INVALID_RATE));
  }

  @ParameterizedTest
  @ValueSource(strings = {"1", "0.000000000001", "999999999.999999999999", "1.0845", "151.20"})
  void plainRatesWithinBoundsAreAccepted(String text) {
    FxRate rate = FxRate.parse(text);

    assertThat(rate.value()).isEqualTo(new BigDecimal(text));
    assertThat(rate.toString()).isEqualTo(text);
  }

  @Test
  void ratesBuiltDirectlyAreBoundedToo() {
    assertThatThrownBy(() -> new FxRate(new BigDecimal("1e9"))).isInstanceOf(LedgerException.class);
    assertThatThrownBy(() -> new FxRate(new BigDecimal("1.0000000000001")))
        .isInstanceOf(LedgerException.class);
    assertThatThrownBy(() -> new FxRate(BigDecimal.ZERO)).isInstanceOf(LedgerException.class);
  }

  private static FxMath.Amounts convert(
      long source, int sourceExponent, int targetExponent, String rate) {
    return FxMath.convert(source, sourceExponent, targetExponent, FxRate.parse(rate));
  }
}
