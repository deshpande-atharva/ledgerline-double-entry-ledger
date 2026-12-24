package com.ledgerline.payments.domain;

import static com.ledgerline.payments.domain.AttemptOutcome.DECLINED;
import static com.ledgerline.payments.domain.AttemptOutcome.FAILED_DEFINITE;
import static com.ledgerline.payments.domain.AttemptOutcome.FAILED_NOT_SENT;
import static com.ledgerline.payments.domain.AttemptOutcome.NOT_FOUND;
import static com.ledgerline.payments.domain.AttemptOutcome.PENDING;
import static com.ledgerline.payments.domain.AttemptOutcome.SUCCEEDED;
import static com.ledgerline.payments.domain.AttemptOutcome.UNKNOWN;
import static com.ledgerline.payments.domain.PaymentOperation.AUTHORIZE;
import static com.ledgerline.payments.domain.PaymentOperation.CANCEL;
import static com.ledgerline.payments.domain.PaymentOperation.CAPTURE;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.Optional;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.EnumSource;

class PaymentRulesTest {

  private static final Instant SENT = Instant.parse("2026-12-01T10:00:00Z");
  private static final Duration SETTLE = Duration.ofSeconds(30);

  @Test
  void outcomesOfAnAuthorization() {
    assertThat(PaymentRules.after(AUTHORIZE, SUCCEEDED)).isEqualTo(PaymentStatus.AUTHORIZED);
    assertThat(PaymentRules.after(AUTHORIZE, DECLINED)).isEqualTo(PaymentStatus.DECLINED);
    assertThat(PaymentRules.after(AUTHORIZE, FAILED_NOT_SENT)).isEqualTo(PaymentStatus.FAILED);
    assertThat(PaymentRules.after(AUTHORIZE, FAILED_DEFINITE)).isEqualTo(PaymentStatus.FAILED);
    assertThat(PaymentRules.after(AUTHORIZE, UNKNOWN)).isEqualTo(PaymentStatus.AUTH_UNKNOWN);
  }

  @Test
  void captureOrCancelNotAppliedLeavesThePaymentAuthorized() {
    for (PaymentOperation op : List.of(CAPTURE, CANCEL)) {
      for (AttemptOutcome outcome : List.of(DECLINED, FAILED_NOT_SENT, FAILED_DEFINITE)) {
        assertThat(PaymentRules.after(op, outcome)).isEqualTo(PaymentStatus.AUTHORIZED);
      }
      assertThat(PaymentRules.after(op, UNKNOWN)).isEqualTo(op.unknown());
    }
    assertThat(PaymentRules.after(CAPTURE, SUCCEEDED)).isEqualTo(PaymentStatus.CAPTURED);
    assertThat(PaymentRules.after(CANCEL, SUCCEEDED)).isEqualTo(PaymentStatus.CANCELED);
  }

  @ParameterizedTest
  @EnumSource(
      value = PaymentOperation.class,
      names = {"AUTHORIZE", "CAPTURE", "CANCEL"})
  void everyOutcomeIsALegalTransitionFromBothTheInFlightAndUnknownState(PaymentOperation op) {
    for (AttemptOutcome outcome : AttemptOutcome.values()) {
      if (outcome == PENDING || outcome == NOT_FOUND) {
        continue;
      }
      PaymentStatus next = PaymentRules.after(op, outcome);
      assertThat(op.inFlight().canMoveTo(PaymentMethod.CARD, next))
          .as(op.inFlight() + " -> " + next)
          .isTrue();
      if (outcome != UNKNOWN) {
        assertThat(op.unknown().canMoveTo(PaymentMethod.CARD, next))
            .as(op.unknown() + " -> " + next)
            .isTrue();
      }
    }
  }

  @Test
  void pendingAndNotFoundDecideNothing() {
    assertThatThrownBy(() -> PaymentRules.after(AUTHORIZE, PENDING))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> PaymentRules.after(CAPTURE, NOT_FOUND))
        .isInstanceOf(IllegalArgumentException.class);
  }

  @Test
  void noRecordWithinTheSettleWindowWaits() {
    assertThat(PaymentRules.afterNoRecord(AUTHORIZE, SENT, SENT.plusSeconds(29), SETTLE))
        .isEqualTo(PaymentRules.NoRecordAction.WAIT);
    assertThat(PaymentRules.afterNoRecord(CAPTURE, SENT, SENT, SETTLE))
        .isEqualTo(PaymentRules.NoRecordAction.WAIT);
  }

  @Test
  void noRecordAfterTheSettleWindowFailsAnAuthorizationAndResendsOthers() {
    Instant after = SENT.plus(SETTLE);
    assertThat(PaymentRules.afterNoRecord(AUTHORIZE, SENT, after, SETTLE))
        .isEqualTo(PaymentRules.NoRecordAction.FAIL);
    assertThat(PaymentRules.afterNoRecord(CAPTURE, SENT, after, SETTLE))
        .isEqualTo(PaymentRules.NoRecordAction.RETRY_SAME_KEY);
    assertThat(PaymentRules.afterNoRecord(CANCEL, SENT, after, SETTLE))
        .isEqualTo(PaymentRules.NoRecordAction.RETRY_SAME_KEY);
  }

  @Test
  void failureCodes() {
    assertThat(PaymentRules.failureCode(result(DECLINED, null))).isEqualTo("DECLINED");
    assertThat(PaymentRules.failureCode(result(DECLINED, "insufficient-funds")))
        .isEqualTo("DECLINED_INSUFFICIENT_FUNDS");
    assertThat(PaymentRules.failureCode(result(DECLINED, "x".repeat(100)))).hasSize(64);
    assertThat(PaymentRules.failureCode(result(FAILED_NOT_SENT, null)))
        .isEqualTo("PROCESSOR_NOT_REACHED");
    assertThat(PaymentRules.failureCode(result(FAILED_DEFINITE, null)))
        .isEqualTo("PROCESSOR_REJECTED");
    assertThatThrownBy(() -> PaymentRules.failureCode(result(UNKNOWN, null)))
        .isInstanceOf(IllegalArgumentException.class);
  }

  @Test
  void processorKeyIsDeterministicAcrossRetriesOfOneOperation() {
    Payment payment = Payments.card(PaymentStatus.AUTHORIZED, 1_000);
    String first = PaymentRules.processorKey(payment.id(), CAPTURE, Payments.none());
    List<Attempt> retried =
        List.of(
            Payments.attempt(CAPTURE, AttemptKind.SEND, first, UNKNOWN),
            Payments.attempt(CAPTURE, AttemptKind.INQUIRY, first, NOT_FOUND),
            Payments.attempt(CAPTURE, AttemptKind.SEND, first, FAILED_NOT_SENT));

    assertThat(first).isEqualTo("pay_" + payment.id() + "_capture_1");
    assertThat(PaymentRules.processorKey(payment.id(), CAPTURE, retried)).isEqualTo(first);
    assertThat(PaymentRules.processorKey(payment.id(), CANCEL, retried))
        .isEqualTo("pay_" + payment.id() + "_cancel_1");
  }

  @Test
  void processorKeyAdvancesOnlyAfterADefiniteRejection() {
    Payment payment = Payments.card(PaymentStatus.AUTHORIZED, 1_000);
    String first = PaymentRules.processorKey(payment.id(), CAPTURE, Payments.none());
    List<Attempt> rejected =
        List.of(Payments.attempt(CAPTURE, AttemptKind.SEND, first, FAILED_DEFINITE));

    assertThat(PaymentRules.processorKey(payment.id(), CAPTURE, rejected))
        .isEqualTo("pay_" + payment.id() + "_capture_2");
  }

  @Test
  void captureAndCancelRequireAnAuthorizedPayment() {
    assertCode(PaymentStatus.CAPTURING, PaymentErrorCode.PAYMENT_OPERATION_IN_PROGRESS);
    assertCode(PaymentStatus.AUTHORIZING, PaymentErrorCode.PAYMENT_OPERATION_IN_PROGRESS);
    assertCode(PaymentStatus.CREATED, PaymentErrorCode.PAYMENT_OPERATION_IN_PROGRESS);
    assertCode(PaymentStatus.AUTH_UNKNOWN, PaymentErrorCode.PAYMENT_OUTCOME_UNKNOWN);
    assertCode(PaymentStatus.CAPTURE_UNKNOWN, PaymentErrorCode.PAYMENT_OUTCOME_UNKNOWN);
    assertCode(PaymentStatus.CAPTURED, PaymentErrorCode.PAYMENT_NOT_AUTHORIZED);
    assertCode(PaymentStatus.DECLINED, PaymentErrorCode.PAYMENT_NOT_AUTHORIZED);
    PaymentRules.requireAuthorized(Payments.card(PaymentStatus.AUTHORIZED, 1_000));
  }

  @Test
  void anAuthorizationIsCapturableUntilJustBeforeItsExpiry() {
    Instant expiresAt = Instant.parse("2026-12-08T10:00:00Z");
    Payment payment =
        Payments.card(PaymentStatus.AUTHORIZED, 1_000).toBuilder()
            .authorizationExpiresAt(Optional.of(expiresAt))
            .build();

    PaymentRules.requireNotExpired(payment, expiresAt.minusNanos(1_000));
    assertThat(payment.authorizationExpired(expiresAt.minusNanos(1_000))).isFalse();
    assertThat(payment.authorizationExpired(expiresAt)).isTrue();
    for (Instant late : List.of(expiresAt, expiresAt.plusSeconds(1))) {
      assertThatThrownBy(() -> PaymentRules.requireNotExpired(payment, late))
          .isInstanceOfSatisfying(
              PaymentException.class,
              e -> assertThat(e.code()).isEqualTo(PaymentErrorCode.PAYMENT_AUTHORIZATION_EXPIRED));
    }
  }

  @Test
  void aPaymentNotYetAuthorizedHasNoExpiry() {
    Payment payment = Payments.card(PaymentStatus.CREATED, 1_000);

    assertThat(payment.authorizationExpired(Instant.MAX)).isFalse();
    PaymentRules.requireNotExpired(payment, Instant.MAX);
  }

  @Test
  void expiredIsTerminalAndReachedOnlyFromAuthorized() {
    assertThat(PaymentStatus.EXPIRED.terminal()).isTrue();
    for (PaymentMethod method : PaymentMethod.values()) {
      for (PaymentStatus from : PaymentStatus.values()) {
        assertThat(from.canMoveTo(method, PaymentStatus.EXPIRED))
            .as(method + " " + from)
            .isEqualTo(from == PaymentStatus.AUTHORIZED);
      }
    }
  }

  @Test
  void captureAmountMustBePositiveAndWithinTheAuthorization() {
    Payment payment = Payments.card(PaymentStatus.AUTHORIZED, 1_000);
    PaymentRules.requireCapturable(payment, 1_000);
    PaymentRules.requireCapturable(payment, 1);
    assertThatThrownBy(() -> PaymentRules.requireCapturable(payment, 1_001))
        .isInstanceOfSatisfying(
            PaymentException.class,
            e -> assertThat(e.code()).isEqualTo(PaymentErrorCode.CAPTURE_EXCEEDS_AUTHORIZED));
    assertThatThrownBy(() -> PaymentRules.requireCapturable(payment, 0))
        .isInstanceOfSatisfying(
            PaymentException.class,
            e -> assertThat(e.code()).isEqualTo(PaymentErrorCode.INVALID_PAYMENT));
  }

  private static void assertCode(PaymentStatus status, PaymentErrorCode code) {
    assertThatThrownBy(() -> PaymentRules.requireAuthorized(Payments.card(status, 1_000)))
        .isInstanceOfSatisfying(PaymentException.class, e -> assertThat(e.code()).isEqualTo(code));
  }

  private static ProcessorResult result(AttemptOutcome outcome, String declineCode) {
    return new ProcessorResult(
        outcome,
        Optional.empty(),
        Optional.empty(),
        Optional.empty(),
        Optional.ofNullable(declineCode),
        0);
  }

  @Test
  void backoffDoublesPerAttemptUpToTheCap() {
    Duration base = Duration.ofSeconds(10);
    Duration max = Duration.ofMinutes(5);
    double top = Math.nextDown(1.0);
    assertThat(PaymentRules.backoff(base, max, 0, top)).isBetween(base.minusMillis(1), base);
    assertThat(PaymentRules.backoff(base, max, 1, top))
        .isBetween(Duration.ofMillis(19_999), Duration.ofSeconds(20));
    assertThat(PaymentRules.backoff(base, max, 3, top))
        .isBetween(Duration.ofMillis(79_999), Duration.ofSeconds(80));
    assertThat(PaymentRules.backoff(base, max, 5, top)).isBetween(max.minusMillis(1), max);
    assertThat(PaymentRules.backoff(base, max, 1_000, top)).isBetween(max.minusMillis(1), max);
  }

  @Test
  void backoffJitterStaysInTheUpperHalfOfTheDelay() {
    Duration base = Duration.ofSeconds(10);
    Duration max = Duration.ofMinutes(5);
    assertThat(PaymentRules.backoff(base, max, 2, 0.0)).isEqualTo(Duration.ofSeconds(20));
    assertThat(PaymentRules.backoff(base, max, 2, 0.5)).isEqualTo(Duration.ofSeconds(30));
    assertThat(PaymentRules.backoff(base, max, 2, Math.nextDown(1.0)))
        .isLessThanOrEqualTo(Duration.ofSeconds(40));
  }

  @Test
  void backoffRejectsInvalidArguments() {
    Duration base = Duration.ofSeconds(1);
    assertThatThrownBy(() -> PaymentRules.backoff(base, base, -1, 0.0))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> PaymentRules.backoff(base, base, 0, 1.0))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> PaymentRules.backoff(base, base, 0, -0.1))
        .isInstanceOf(IllegalArgumentException.class);
  }

  @Test
  void aFenceIsDoneWhenConfirmedRejectedWhenRefusedAndOtherwiseSentAgain() {
    assertThat(PaymentRules.afterFence(SUCCEEDED)).isEqualTo(FenceState.DONE);
    assertThat(PaymentRules.afterFence(FAILED_DEFINITE)).isEqualTo(FenceState.REJECTED);
    assertThat(PaymentRules.afterFence(DECLINED)).isEqualTo(FenceState.REJECTED);
    assertThat(PaymentRules.afterFence(UNKNOWN)).isEqualTo(FenceState.PENDING);
    assertThat(PaymentRules.afterFence(FAILED_NOT_SENT)).isEqualTo(FenceState.PENDING);
    assertThatThrownBy(() -> PaymentRules.afterFence(PENDING))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> PaymentRules.afterFence(NOT_FOUND))
        .isInstanceOf(IllegalArgumentException.class);
  }

  @Test
  void aFenceNeverDecidesAPaymentStatus() {
    assertThatThrownBy(() -> PaymentRules.after(PaymentOperation.FENCE, SUCCEEDED))
        .isInstanceOf(IllegalArgumentException.class);
  }
}
