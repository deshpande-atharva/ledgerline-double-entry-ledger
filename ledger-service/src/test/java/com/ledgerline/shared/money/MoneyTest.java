package com.ledgerline.shared.money;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import org.junit.jupiter.api.Test;

class MoneyTest {

  private static final CurrencyCode USD = CurrencyCode.of("USD");
  private static final CurrencyCode EUR = CurrencyCode.of("EUR");

  @Test
  void addsAndSubtractsExactly() {
    Money a = Money.of(1_005, USD);
    Money b = Money.of(-2_010, USD);

    assertThat(a.plus(b)).isEqualTo(Money.of(-1_005, USD));
    assertThat(a.minus(b)).isEqualTo(Money.of(3_015, USD));
    assertThat(a.negate()).isEqualTo(Money.of(-1_005, USD));
  }

  @Test
  void additionOverflowRaisesDomainError() {
    Money max = Money.of(Long.MAX_VALUE, USD);

    assertThatThrownBy(() -> max.plus(Money.of(1, USD)))
        .isInstanceOf(AmountOverflowException.class);
    assertThatThrownBy(() -> Money.of(Long.MIN_VALUE, USD).minus(Money.of(1, USD)))
        .isInstanceOf(AmountOverflowException.class);
    assertThatThrownBy(() -> Money.of(Long.MIN_VALUE, USD).negate())
        .isInstanceOf(AmountOverflowException.class);
  }

  @Test
  void arithmeticAcrossCurrenciesIsRejected() {
    assertThatThrownBy(() -> Money.of(1, USD).plus(Money.of(1, EUR)))
        .isInstanceOf(CurrencyMismatchException.class);
    assertThatThrownBy(() -> Money.of(1, USD).minus(Money.of(1, EUR)))
        .isInstanceOf(CurrencyMismatchException.class);
  }

  @Test
  void equalityIncludesCurrency() {
    assertThat(Money.of(100, USD)).isNotEqualTo(Money.of(100, EUR));
    assertThat(Money.of(100, USD)).isEqualTo(Money.of(100, CurrencyCode.of("USD")));
  }

  @Test
  void signPredicates() {
    assertThat(Money.zero(USD).isZero()).isTrue();
    assertThat(Money.of(1, USD).isPositive()).isTrue();
    assertThat(Money.of(-1, USD).isNegative()).isTrue();
  }

  @Test
  void currencyCodeMustBeThreeUppercaseLetters() {
    assertThatThrownBy(() -> CurrencyCode.of("usd")).isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> CurrencyCode.of("US")).isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> CurrencyCode.of("US1")).isInstanceOf(IllegalArgumentException.class);
  }
}
