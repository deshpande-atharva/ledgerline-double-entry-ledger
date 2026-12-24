package com.ledgerline.payments.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.payments.domain.CallbackRules.Verdict;
import java.time.Instant;
import java.util.Optional;
import java.util.OptionalLong;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.EnumSource;

class CallbackRulesTest {

  private static ProcessorCallback callback(AttemptOutcome outcome, Long amount) {
    return new ProcessorCallback(
        "evt_1",
        PaymentOperation.CAPTURE,
        "pay_x_capture_1",
        outcome,
        Optional.of("cap_1"),
        amount == null ? OptionalLong.empty() : OptionalLong.of(amount),
        Instant.parse("2026-12-24T10:00:00Z"));
  }

  @ParameterizedTest
  @EnumSource(
      value = AttemptOutcome.class,
      names = {"SUCCEEDED", "DECLINED", "FAILED_DEFINITE"})
  void aCallbackResolvesAnOperationStillAwaitingItsOutcome(AttemptOutcome outcome) {
    assertThat(
            CallbackRules.verdict(
                true, Optional.empty(), callback(outcome, null), OptionalLong.of(500)))
        .isEqualTo(Verdict.APPLY);
  }

  @Test
  void aCallbackAgreeingWithTheRecordedOutcomeIsANoOp() {
    assertThat(
            CallbackRules.verdict(
                false,
                Optional.of(AttemptOutcome.SUCCEEDED),
                callback(AttemptOutcome.SUCCEEDED, 500L),
                OptionalLong.of(500)))
        .isEqualTo(Verdict.NO_OP);
    assertThat(
            CallbackRules.verdict(
                false,
                Optional.of(AttemptOutcome.DECLINED),
                callback(AttemptOutcome.FAILED_DEFINITE, null),
                OptionalLong.empty()))
        .as("declined and failed both mean not applied")
        .isEqualTo(Verdict.NO_OP);
  }

  @Test
  void aCallbackContradictingTheRecordedEffectIsAConflict() {
    assertThat(
            CallbackRules.verdict(
                false,
                Optional.of(AttemptOutcome.SUCCEEDED),
                callback(AttemptOutcome.FAILED_DEFINITE, null),
                OptionalLong.of(500)))
        .isEqualTo(Verdict.CONFLICT);
    assertThat(
            CallbackRules.verdict(
                false,
                Optional.of(AttemptOutcome.DECLINED),
                callback(AttemptOutcome.SUCCEEDED, null),
                OptionalLong.empty()))
        .isEqualTo(Verdict.CONFLICT);
  }

  @Test
  void anEffectReportedForAnOperationGivenUpWithoutADefiniteOutcomeIsAConflict() {
    assertThat(
            CallbackRules.verdict(
                false,
                Optional.empty(),
                callback(AttemptOutcome.SUCCEEDED, null),
                OptionalLong.empty()))
        .isEqualTo(Verdict.CONFLICT);
    assertThat(
            CallbackRules.verdict(
                false,
                Optional.empty(),
                callback(AttemptOutcome.DECLINED, null),
                OptionalLong.empty()))
        .isEqualTo(Verdict.NO_OP);
  }

  @Test
  void aSuccessForADifferentAmountIsAConflictEvenWhileAwaiting() {
    assertThat(
            CallbackRules.verdict(
                true,
                Optional.empty(),
                callback(AttemptOutcome.SUCCEEDED, 499L),
                OptionalLong.of(500)))
        .isEqualTo(Verdict.CONFLICT);
  }

  @Test
  void refundStatusesRecordTheirDefiniteOutcome() {
    assertThat(CallbackRules.recorded(RefundStatus.SUCCEEDED)).contains(AttemptOutcome.SUCCEEDED);
    assertThat(CallbackRules.recorded(RefundStatus.FAILED))
        .contains(AttemptOutcome.FAILED_DEFINITE);
    assertThat(CallbackRules.recorded(RefundStatus.PROCESSING)).isEmpty();
    assertThat(CallbackRules.recorded(RefundStatus.UNKNOWN)).isEmpty();
  }

  @Test
  void aCallbackReportsOnlyDefiniteOutcomesAndNeverFences() {
    assertThatThrownBy(() -> callback(AttemptOutcome.UNKNOWN, null))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() ->
            new ProcessorCallback(
                "e",
                PaymentOperation.FENCE,
                "k",
                AttemptOutcome.SUCCEEDED,
                Optional.empty(),
                OptionalLong.empty(),
                Instant.EPOCH))
        .isInstanceOf(IllegalArgumentException.class);
  }
}
