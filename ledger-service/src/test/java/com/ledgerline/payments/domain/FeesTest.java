package com.ledgerline.payments.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import org.junit.jupiter.api.Test;

class FeesTest {

  @Test
  void basisPointsAreRoundedHalfEven() {
    assertThat(Fees.fee(50, 100, 0)).as("0.5 rounds to the even 0").isZero();
    assertThat(Fees.fee(150, 100, 0)).as("1.5 rounds to the even 2").isEqualTo(2);
    assertThat(Fees.fee(250, 100, 0)).as("2.5 rounds to the even 2").isEqualTo(2);
    assertThat(Fees.fee(151, 100, 0)).as("1.51 rounds up").isEqualTo(2);
    assertThat(Fees.fee(149, 100, 0)).as("1.49 rounds down").isEqualTo(1);
  }

  @Test
  void fixedFeeIsAddedAfterRounding() {
    assertThat(Fees.fee(10_000, 290, 30)).isEqualTo(320);
    assertThat(Fees.fee(1_000, 0, 30)).isEqualTo(30);
    assertThat(Fees.fee(1_000, 0, 0)).isZero();
  }

  @Test
  void feeNeverExceedsTheCapturedAmount() {
    assertThat(Fees.fee(20, 0, 30)).isEqualTo(20);
    assertThat(Fees.fee(100, 10_000, 1)).isEqualTo(100);
    assertThat(Fees.fee(Long.MAX_VALUE, 10_000, Long.MAX_VALUE)).isEqualTo(Long.MAX_VALUE);
  }

  @Test
  void largeAmountsDoNotOverflow() {
    assertThat(Fees.fee(Long.MAX_VALUE, 1, 0)).isEqualTo(922_337_203_685_478L);
  }

  @Test
  void invalidInputsAreRejected() {
    assertThatThrownBy(() -> Fees.fee(0, 100, 0)).isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> Fees.fee(100, -1, 0)).isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> Fees.fee(100, 10_001, 0)).isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> Fees.fee(100, 0, -1)).isInstanceOf(IllegalArgumentException.class);
  }
}
