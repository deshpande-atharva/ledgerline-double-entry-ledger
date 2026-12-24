package com.ledgerline.payments.application;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.payments.domain.AttemptOutcome;
import com.ledgerline.payments.domain.PaymentErrorCode;
import com.ledgerline.payments.domain.PaymentException;
import com.ledgerline.payments.domain.PaymentOperation;
import com.ledgerline.payments.domain.ProcessorCallback;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;
import tools.jackson.databind.json.JsonMapper;

class CallbackPayloadsTest {

  private static final JsonMapper JSON = JsonMapper.builder().build();

  @Test
  void aWellFormedCallbackIsRead() {
    ProcessorCallback c =
        CallbackPayloads.parse(
            JSON,
            """
            {"eventId":"evt_1","operation":"REFUND","idempotencyKey":"pay_1_refund_2_1",\
            "outcome":"FAILED","reference":"ref_1","amountMinor":250,"currency":"USD",\
            "occurredAt":"2026-12-24T10:00:00Z"}\
            """);

    assertThat(c.operation()).isEqualTo(PaymentOperation.REFUND);
    assertThat(c.outcome()).isEqualTo(AttemptOutcome.FAILED_DEFINITE);
    assertThat(c.amountMinor()).hasValue(250);
    assertThat(c.reference()).contains("ref_1");
  }

  @ParameterizedTest
  @ValueSource(
      strings = {
        "not json",
        "[]",
        "{\"eventId\":\"e\",\"operation\":\"CAPTURE\",\"idempotencyKey\":\"k\","
            + "\"outcome\":\"SUCCEEDED\",\"occurredAt\":\"2026-12-24T10:00:00Z\",\"extra\":1}",
        "{\"operation\":\"CAPTURE\",\"idempotencyKey\":\"k\","
            + "\"outcome\":\"SUCCEEDED\",\"occurredAt\":\"2026-12-24T10:00:00Z\"}",
        "{\"eventId\":\"e\",\"operation\":\"FENCE\",\"idempotencyKey\":\"k\","
            + "\"outcome\":\"SUCCEEDED\",\"occurredAt\":\"2026-12-24T10:00:00Z\"}",
        "{\"eventId\":\"e\",\"operation\":\"CAPTURE\",\"idempotencyKey\":\"k\","
            + "\"outcome\":\"UNKNOWN\",\"occurredAt\":\"2026-12-24T10:00:00Z\"}",
        "{\"eventId\":\"e\",\"operation\":\"CAPTURE\",\"idempotencyKey\":\"k\","
            + "\"outcome\":\"SUCCEEDED\",\"occurredAt\":\"yesterday\"}",
        "{\"eventId\":\"e\",\"operation\":\"CAPTURE\",\"idempotencyKey\":\"k\","
            + "\"outcome\":\"SUCCEEDED\",\"occurredAt\":\"2026-12-24T10:00:00Z\","
            + "\"amountMinor\":\"5\"}",
        "{\"eventId\":\"e\",\"operation\":\"CAPTURE\",\"idempotencyKey\":\"k\","
            + "\"outcome\":\"SUCCEEDED\",\"occurredAt\":\"2026-12-24T10:00:00Z\","
            + "\"amountMinor\":0}",
        "{\"eventId\":7,\"operation\":\"CAPTURE\",\"idempotencyKey\":\"k\","
            + "\"outcome\":\"SUCCEEDED\",\"occurredAt\":\"2026-12-24T10:00:00Z\"}"
      })
  void anythingElseIsMalformed(String body) {
    assertThatThrownBy(() -> CallbackPayloads.parse(JSON, body))
        .isInstanceOfSatisfying(
            PaymentException.class,
            e -> assertThat(e.code()).isEqualTo(PaymentErrorCode.CALLBACK_MALFORMED));
  }
}
