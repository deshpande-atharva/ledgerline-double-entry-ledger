package com.ledgerline.shared.money;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.CsvSource;
import org.junit.jupiter.params.provider.ValueSource;

class CurrencyUnitTest {

  private static final CurrencyUnit USD = new CurrencyUnit(CurrencyCode.of("USD"), 2);
  private static final CurrencyUnit JPY = new CurrencyUnit(CurrencyCode.of("JPY"), 0);
  private static final CurrencyUnit KWD = new CurrencyUnit(CurrencyCode.of("KWD"), 3);

  @ParameterizedTest
  @CsvSource({
    "USD, 2, 0, 0",
    "USD, 2, 1, 100",
    "USD, 2, 1.5, 150",
    "USD, 2, 1.05, 105",
    "USD, 2, -12.34, -1234",
    "JPY, 0, 1500, 1500",
    "KWD, 3, 1.005, 1005",
    "KWD, 3, 0.001, 1",
    "USD, 2, 92233720368547758.07, 9223372036854775807"
  })
  void parsesWithinExponent(String code, int exponent, String input, long expectedMinor) {
    CurrencyUnit unit = new CurrencyUnit(CurrencyCode.of(code), exponent);

    assertThat(unit.parse(input)).isEqualTo(Money.of(expectedMinor, CurrencyCode.of(code)));
  }

  @Test
  void rejectsExcessPrecisionInsteadOfRounding() {
    assertThatThrownBy(() -> USD.parse("1.005")).isInstanceOf(InvalidAmountFormatException.class);
    assertThatThrownBy(() -> JPY.parse("1.5")).isInstanceOf(InvalidAmountFormatException.class);
    assertThatThrownBy(() -> JPY.parse("1.0")).isInstanceOf(InvalidAmountFormatException.class);
    assertThatThrownBy(() -> USD.parse("1.000")).isInstanceOf(InvalidAmountFormatException.class);
    assertThatThrownBy(() -> KWD.parse("0.0001")).isInstanceOf(InvalidAmountFormatException.class);
  }

  @ParameterizedTest
  @ValueSource(strings = {"", " 1", "1 ", "+1", "1.", ".5", "01", "1e3", "1,00", "--1", "abc"})
  void rejectsMalformedInput(String input) {
    assertThatThrownBy(() -> USD.parse(input)).isInstanceOf(InvalidAmountFormatException.class);
  }

  @Test
  void rejectsValuesBeyondLongRange() {
    assertThatThrownBy(() -> USD.parse("92233720368547758.08"))
        .isInstanceOf(AmountOverflowException.class);
    assertThatThrownBy(() -> JPY.parse("99999999999999999999"))
        .isInstanceOf(AmountOverflowException.class);
  }

  @ParameterizedTest
  @CsvSource({"0, 0.00", "5, 0.05", "-5, -0.05", "123456, 1234.56", "-100, -1.00"})
  void formatsWithExactlyExponentDigits(long minor, String expected) {
    assertThat(USD.format(Money.of(minor, CurrencyCode.of("USD")))).isEqualTo(expected);
  }

  @Test
  void formatsZeroAndThreeDecimalCurrencies() {
    assertThat(JPY.format(Money.of(1500, CurrencyCode.of("JPY")))).isEqualTo("1500");
    assertThat(KWD.format(Money.of(1, CurrencyCode.of("KWD")))).isEqualTo("0.001");
  }

  @Test
  void exponentMustBeInSupportedRange() {
    assertThatThrownBy(() -> new CurrencyUnit(CurrencyCode.of("XXX"), 5))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> new CurrencyUnit(CurrencyCode.of("XXX"), -1))
        .isInstanceOf(IllegalArgumentException.class);
  }
}
