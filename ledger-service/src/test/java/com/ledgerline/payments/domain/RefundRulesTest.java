package com.ledgerline.payments.domain;

import static com.ledgerline.payments.domain.Payments.captured;
import static com.ledgerline.payments.domain.Payments.refund;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.time.Instant;
import java.util.List;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.EnumSource;

class RefundRulesTest {

  private static final Instant AT = Instant.parse("2026-12-02T11:00:00Z");

  @Test
  void refundStateMachineAllowsOnlyForwardMoves() {
    assertThat(RefundStatus.PROCESSING.canMoveTo(RefundStatus.SUCCEEDED)).isTrue();
    assertThat(RefundStatus.PROCESSING.canMoveTo(RefundStatus.FAILED)).isTrue();
    assertThat(RefundStatus.PROCESSING.canMoveTo(RefundStatus.UNKNOWN)).isTrue();
    assertThat(RefundStatus.UNKNOWN.canMoveTo(RefundStatus.SUCCEEDED)).isTrue();
    assertThat(RefundStatus.UNKNOWN.canMoveTo(RefundStatus.FAILED)).isTrue();
    assertThat(RefundStatus.UNKNOWN.canMoveTo(RefundStatus.PROCESSING)).isFalse();
    for (RefundStatus to : RefundStatus.values()) {
      assertThat(RefundStatus.SUCCEEDED.canMoveTo(to)).isFalse();
      assertThat(RefundStatus.FAILED.canMoveTo(to)).isFalse();
      assertThat(RefundStatus.PROCESSING.canMoveTo(RefundStatus.PROCESSING)).isFalse();
    }
  }

  @Test
  void illegalRefundTransitionIsRefusedAndTerminalStatesRecordCompletion() {
    Refund failed = refund(100, RefundStatus.PROCESSING).withStatus(RefundStatus.FAILED, AT);
    assertThat(failed.completedAt()).contains(AT);
    assertThatThrownBy(() -> failed.withStatus(RefundStatus.SUCCEEDED, AT))
        .isInstanceOf(IllegalStateException.class);
    Refund unknown = refund(100, RefundStatus.PROCESSING).withStatus(RefundStatus.UNKNOWN, AT);
    assertThat(unknown.completedAt()).isEmpty();
  }

  @Test
  void everyRefundThatHasNotFailedReservesItsAmount() {
    List<Refund> refunds =
        List.of(
            refund(100, RefundStatus.SUCCEEDED),
            refund(200, RefundStatus.PROCESSING),
            refund(300, RefundStatus.UNKNOWN),
            refund(400, RefundStatus.FAILED));
    assertThat(PaymentRules.refundable(1_000, refunds)).isEqualTo(400);
    assertThat(PaymentRules.refunded(refunds)).isEqualTo(100);
    assertThat(PaymentRules.refundable(500, refunds)).isZero();
  }

  @Test
  void paymentStatusIsDerivedFromTheSucceededTotal() {
    assertThat(PaymentRules.statusAfterRefunds(1_000, 0)).isEqualTo(PaymentStatus.CAPTURED);
    assertThat(PaymentRules.statusAfterRefunds(1_000, 1))
        .isEqualTo(PaymentStatus.PARTIALLY_REFUNDED);
    assertThat(PaymentRules.statusAfterRefunds(1_000, 999))
        .isEqualTo(PaymentStatus.PARTIALLY_REFUNDED);
    assertThat(PaymentRules.statusAfterRefunds(1_000, 1_000)).isEqualTo(PaymentStatus.REFUNDED);
    assertThatThrownBy(() -> PaymentRules.statusAfterRefunds(1_000, 1_001))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> PaymentRules.statusAfterRefunds(1_000, -1))
        .isInstanceOf(IllegalArgumentException.class);
  }

  @Test
  void refundOutcomeDecidesTheRefundStatus() {
    assertThat(PaymentRules.refundAfter(AttemptOutcome.SUCCEEDED))
        .isEqualTo(RefundStatus.SUCCEEDED);
    assertThat(PaymentRules.refundAfter(AttemptOutcome.DECLINED)).isEqualTo(RefundStatus.FAILED);
    assertThat(PaymentRules.refundAfter(AttemptOutcome.FAILED_DEFINITE))
        .isEqualTo(RefundStatus.FAILED);
    assertThat(PaymentRules.refundAfter(AttemptOutcome.FAILED_NOT_SENT))
        .isEqualTo(RefundStatus.FAILED);
    assertThat(PaymentRules.refundAfter(AttemptOutcome.UNKNOWN)).isEqualTo(RefundStatus.UNKNOWN);
    assertThatThrownBy(() -> PaymentRules.refundAfter(AttemptOutcome.NOT_FOUND))
        .isInstanceOf(IllegalArgumentException.class);
  }

  @Test
  void refundWithinTheRemainingAmountIsAccepted() {
    Payment payment = captured(PaymentStatus.PARTIALLY_REFUNDED, 1_000);
    PaymentRules.requireRefundable(
        payment,
        600,
        List.of(refund(300, RefundStatus.SUCCEEDED), refund(100, RefundStatus.UNKNOWN)));
  }

  @Test
  void refundBeyondWhatRefundsInProgressLeaveIsRejected() {
    Payment payment = captured(PaymentStatus.CAPTURED, 1_000);
    assertThatThrownBy(() ->
            PaymentRules.requireRefundable(
                payment, 601, List.of(refund(400, RefundStatus.PROCESSING))))
        .extracting(e -> ((PaymentException) e).code())
        .isEqualTo(PaymentErrorCode.REFUND_EXCEEDS_CAPTURED);
    assertThatThrownBy(() -> PaymentRules.requireRefundable(payment, 0, List.of()))
        .extracting(e -> ((PaymentException) e).code())
        .isEqualTo(PaymentErrorCode.INVALID_PAYMENT);
  }

  @ParameterizedTest
  @EnumSource(
      value = PaymentStatus.class,
      names = {"AUTHORIZED", "DECLINED", "FAILED", "CANCELED"})
  void paymentNeverCapturedIsNotRefundable(PaymentStatus status) {
    assertThatThrownBy(
            () -> PaymentRules.requireRefundable(Payments.card(status, 1_000), 1, List.of()))
        .extracting(e -> ((PaymentException) e).code())
        .isEqualTo(PaymentErrorCode.PAYMENT_NOT_REFUNDABLE);
  }

  @Test
  void unresolvedOperationsBlockRefunds() {
    assertThatThrownBy(() ->
            PaymentRules.requireRefundable(
                Payments.card(PaymentStatus.CAPTURE_UNKNOWN, 1_000), 1, List.of()))
        .extracting(e -> ((PaymentException) e).code())
        .isEqualTo(PaymentErrorCode.PAYMENT_OUTCOME_UNKNOWN);
    assertThatThrownBy(() ->
            PaymentRules.requireRefundable(
                Payments.card(PaymentStatus.CAPTURING, 1_000), 1, List.of()))
        .extracting(e -> ((PaymentException) e).code())
        .isEqualTo(PaymentErrorCode.PAYMENT_OPERATION_IN_PROGRESS);
  }

  @Test
  void refundKeyIsFixedPerRefund() {
    PaymentId payment = PaymentId.random();
    RefundId refund = RefundId.random();
    assertThat(PaymentRules.refundKey(payment, refund))
        .isEqualTo("pay_" + payment.value() + "_refund_" + refund.value() + "_1")
        .isEqualTo(PaymentRules.refundKey(payment, refund));
  }
}
