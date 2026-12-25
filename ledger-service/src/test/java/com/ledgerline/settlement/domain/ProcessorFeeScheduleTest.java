package com.ledgerline.settlement.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.shared.money.CurrencyCode;
import java.util.UUID;
import org.junit.jupiter.api.Test;

class ProcessorFeeScheduleTest {

  private static ProcessorFeeSchedule schedule(int bps, long fixed, RefundFeePolicy policy) {
    return new ProcessorFeeSchedule(UUID.randomUUID(), CurrencyCode.of("USD"), bps, fixed, policy);
  }

  @Test
  void basisPointsRoundHalfEvenBeforeTheFixedFeeIsAdded() {
    ProcessorFeeSchedule onePercent = schedule(100, 0, RefundFeePolicy.NONE);
    assertThat(onePercent.feeFor(SettlementItemKind.CAPTURE, 50)).isZero();
    assertThat(onePercent.feeFor(SettlementItemKind.CAPTURE, 150)).isEqualTo(2);
    assertThat(onePercent.feeFor(SettlementItemKind.CAPTURE, 250)).isEqualTo(2);
    assertThat(onePercent.feeFor(SettlementItemKind.CAPTURE, 251)).isEqualTo(3);
    assertThat(schedule(290, 30, RefundFeePolicy.NONE).feeFor(SettlementItemKind.CAPTURE, 10_000))
        .isEqualTo(320);
  }

  @Test
  void theFeeNeverExceedsTheItemGross() {
    assertThat(schedule(10_000, 5, RefundFeePolicy.NONE).feeFor(SettlementItemKind.CAPTURE, 10))
        .isEqualTo(10);
    assertThat(schedule(0, 30, RefundFeePolicy.NONE).feeFor(SettlementItemKind.CAPTURE, 1))
        .isEqualTo(1);
    assertThat(
            schedule(10_000, Long.MAX_VALUE, RefundFeePolicy.NONE)
                .feeFor(SettlementItemKind.CAPTURE, Long.MAX_VALUE))
        .isEqualTo(Long.MAX_VALUE);
  }

  @Test
  void refundsCarryNoFeeByDefaultAndTheScheduledFeeWhenCharged() {
    assertThat(schedule(100, 30, RefundFeePolicy.NONE).feeFor(SettlementItemKind.REFUND, -150))
        .isZero();
    assertThat(schedule(100, 30, RefundFeePolicy.CHARGE).feeFor(SettlementItemKind.REFUND, -150))
        .isEqualTo(32);
    assertThat(
            schedule(10_000, 0, RefundFeePolicy.CHARGE)
                .feeFor(SettlementItemKind.REFUND, Long.MIN_VALUE + 1))
        .isEqualTo(Long.MAX_VALUE);
  }

  @Test
  void theGrossSignMustMatchTheKind() {
    ProcessorFeeSchedule fees = schedule(100, 0, RefundFeePolicy.CHARGE);
    assertThatThrownBy(() -> fees.feeFor(SettlementItemKind.CAPTURE, 0))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> fees.feeFor(SettlementItemKind.CAPTURE, -1))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> fees.feeFor(SettlementItemKind.REFUND, 1))
        .isInstanceOf(IllegalArgumentException.class);
  }

  @Test
  void invalidSchedulesAreRejected() {
    for (int bps : new int[] {-1, 10_001}) {
      assertThatThrownBy(() -> schedule(bps, 0, RefundFeePolicy.NONE))
          .isInstanceOfSatisfying(
              SettlementException.class,
              e -> assertThat(e.code()).isEqualTo(SettlementErrorCode.INVALID_FEE_SCHEDULE));
    }
    assertThatThrownBy(() -> schedule(0, -1, RefundFeePolicy.NONE))
        .isInstanceOf(SettlementException.class);
  }
}
