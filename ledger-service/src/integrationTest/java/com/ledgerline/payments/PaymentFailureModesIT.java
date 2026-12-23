package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import io.ledgerline.simulator.FaultMode;
import io.ledgerline.simulator.Operation;
import java.time.Duration;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;

/**
 * Each simulator failure mode, the payment status it leads to, how an unknown outcome is resolved
 * with the same processor, and the resulting ledger effects.
 */
class PaymentFailureModesIT extends PaymentsApiTest {

  private static final Duration RESOLUTION = Duration.ofSeconds(15);

  @Test
  void timeoutAfterProcessingIsResolvedToOneAuthorizationAndOneCapture() {
    PaymentFixture f = fixture(100, "0.00", null);
    SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.TIMEOUT_AFTER, 1);
    Response created =
        createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "AUTOMATIC"));

    assertThat(created.status()).as(created.text()).isEqualTo(202);
    assertThat(created.json().path("status").asString()).isEqualTo("AUTH_UNKNOWN");
    assertThat(lastAttempt(created.json()).path("errorClass").asString()).isEqualTo("READ_TIMEOUT");
    assertThat(SIM_A.engine().processed(Operation.AUTHORIZE)).isEqualTo(1);

    JsonNode resolved = awaitStatus(id(created), "CAPTURED", RESOLUTION);
    assertThat(SIM_A.engine().processed(Operation.AUTHORIZE)).isEqualTo(1);
    assertThat(SIM_A.engine().processed(Operation.CAPTURE)).isEqualTo(1);
    assertThat(paymentTransactions(id(created), "PAYMENT_CAPTURE")).isEqualTo(1);
    assertThat(resolved.path("events").findValuesAsString("cause"))
        .contains("AUTHORIZE_UNKNOWN", "INQUIRY_SUCCEEDED", "CAPTURE_SUCCEEDED");
    assertThat(postedBalance(f.simAReceivable())).isEqualTo(1_000);
    assertThat(SIM_B.engine().received(Operation.AUTHORIZE)).isZero();
  }

  @Test
  void errorAfterProcessingIsUnknownAndResolvesToAuthorized() {
    PaymentFixture f = fixture(0, "0.00", null);
    SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.ERROR_AFTER, 1);
    Response created =
        createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL"));
    assertThat(created.status()).isEqualTo(202);
    assertThat(lastAttempt(created.json()).path("errorClass").asString()).isEqualTo("HTTP_500");

    JsonNode resolved = awaitStatus(id(created), "AUTHORIZED", RESOLUTION);
    assertThat(resolved.path("processorReference").isString()).isTrue();
    assertThat(SIM_A.engine().processed(Operation.AUTHORIZE)).isEqualTo(1);
  }

  @Test
  void errorBeforeProcessingFailsOnlyAfterTheSettleWindow() throws InterruptedException {
    PaymentFixture f = fixture(0, "0.00", null);
    SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.ERROR_BEFORE, 1);
    Response created =
        createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "AUTOMATIC"));
    assertThat(created.json().path("status").asString()).isEqualTo("AUTH_UNKNOWN");

    Thread.sleep(200);
    jobs.resolveDue();
    JsonNode waiting = payment(id(created));
    assertThat(waiting.path("status").asString()).isEqualTo("AUTH_UNKNOWN");
    assertThat(lastAttempt(waiting).path("outcome").asString()).isEqualTo("NOT_FOUND");

    JsonNode failed = awaitStatus(id(created), "FAILED", RESOLUTION);
    assertThat(failed.path("failureCode").asString()).isEqualTo("PROCESSOR_NO_RECORD");
    assertThat(SIM_A.engine().processed(Operation.AUTHORIZE)).isZero();
    assertThat(SIM_A.engine().received(Operation.CAPTURE)).isZero();
    assertThat(postedBalance(f.simAReceivable())).isZero();
  }

  @Test
  void connectionDroppedAfterProcessingIsUnknownAndResolves() {
    PaymentFixture f = fixture(0, "0.00", null);
    SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.DROP_AFTER, 1);
    Response created =
        createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL"));
    assertThat(created.json().path("status").asString()).isEqualTo("AUTH_UNKNOWN");
    assertThat(lastAttempt(created.json()).path("errorClass").asString())
        .isEqualTo("CONNECTION_LOST");
    awaitStatus(id(created), "AUTHORIZED", RESOLUTION);
  }

  @Test
  void malformedAnswerIsUnknownAndResolves() {
    PaymentFixture f = fixture(0, "0.00", null);
    SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.MALFORMED_AFTER, 1);
    Response created =
        createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL"));
    assertThat(created.json().path("status").asString()).isEqualTo("AUTH_UNKNOWN");
    assertThat(lastAttempt(created.json()).path("errorClass").asString())
        .isEqualTo("MALFORMED_RESPONSE");
    awaitStatus(id(created), "AUTHORIZED", RESOLUTION);
  }

  @Test
  void definiteRejectionsAndDeclinesFailWithoutLedgerEffect() {
    PaymentFixture f = fixture(0, "0.00", null);
    Response rejected =
        createPayment(
            key(), cardPayment(f.merchantId(), "10.00", "tok_sim_authorize_reject", "AUTOMATIC"));
    assertThat(rejected.status()).isEqualTo(201);
    assertThat(rejected.json().path("status").asString()).isEqualTo("FAILED");
    assertThat(rejected.json().path("failureCode").asString()).isEqualTo("PROCESSOR_REJECTED");

    Response insufficient =
        createPayment(
            key(),
            cardPayment(
                f.merchantId(), "10.00", "tok_sim_authorize_insufficient_funds", "AUTOMATIC"));
    assertThat(insufficient.json().path("status").asString()).isEqualTo("DECLINED");
    assertThat(insufficient.json().path("failureCode").asString())
        .isEqualTo("DECLINED_INSUFFICIENT_FUNDS");
    assertThat(postedBalance(f.simAReceivable())).isZero();
  }

  @Test
  void refusedConnectionFailsAsNotSentAndIsNotRerouted() {
    PaymentFixture f = fixture(0, "0.00", null);
    SIM_A.refuseConnections(true);
    Response created =
        createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "AUTOMATIC"));
    assertThat(created.status()).isEqualTo(201);
    assertThat(created.json().path("status").asString()).isEqualTo("FAILED");
    assertThat(created.json().path("failureCode").asString()).isEqualTo("PROCESSOR_NOT_REACHED");
    assertThat(lastAttempt(created.json()).path("outcome").asString()).isEqualTo("FAILED_NOT_SENT");
    assertThat(created.json().path("processorId").asString()).isEqualTo(f.simA().toString());
    assertThat(SIM_B.engine().received(Operation.AUTHORIZE)).isZero();
  }

  @Test
  void captureLostBeforeProcessingIsResentWithTheSameKeyAfterTheSettleWindow() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL")));
    SIM_A.engine().script(Operation.CAPTURE, FaultMode.ERROR_BEFORE, 1);
    Response capture = capture(paymentId, key(), "10.00");
    assertThat(capture.status()).isEqualTo(202);
    assertThat(capture.json().path("status").asString()).isEqualTo("CAPTURE_UNKNOWN");

    JsonNode captured = awaitStatus(paymentId, "CAPTURED", RESOLUTION);
    assertThat(SIM_A.engine().processed(Operation.CAPTURE)).isEqualTo(1);
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);
    String firstKey = firstAttempt(captured, "CAPTURE").path("processorIdempotencyKey").asString();
    captured
        .path("attempts")
        .forEach(a -> {
          if (a.path("operation").asString().equals("CAPTURE")) {
            assertThat(a.path("processorIdempotencyKey").asString()).isEqualTo(firstKey);
          }
        });
    assertThat(captured.path("events").findValuesAsString("cause")).contains("CAPTURE_SUCCEEDED");
  }

  @Test
  void captureTimeoutIsResolvedByInquiryWithoutResendingEvenWithoutDuplicateProtection() {
    PaymentFixture f = fixture(0, "0.00", null);
    SIM_A.engine().configure(SIM_A.engine().settings().withDuplicateProtection(false));
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL")));
    SIM_A.engine().script(Operation.CAPTURE, FaultMode.TIMEOUT_AFTER, 1);
    Response capture = capture(paymentId, key(), "4.00");
    assertThat(capture.json().path("status").asString()).isEqualTo("CAPTURE_UNKNOWN");

    awaitStatus(paymentId, "CAPTURED", RESOLUTION);
    assertThat(SIM_A.engine().received(Operation.CAPTURE)).isEqualTo(1);
    assertThat(SIM_A.engine().processed(Operation.CAPTURE)).isEqualTo(1);
    assertThat(postedBalance(f.simAReceivable())).isEqualTo(400);
  }

  @Test
  void cancelWithUnknownOutcomeResolvesToCanceled() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL")));
    SIM_A.engine().script(Operation.CANCEL, FaultMode.ERROR_AFTER, 1);
    Response cancel = cancel(paymentId, key());
    assertThat(cancel.status()).isEqualTo(202);
    assertThat(cancel.json().path("status").asString()).isEqualTo("CANCEL_UNKNOWN");
    Response blocked = capture(paymentId, key(), "1.00");
    assertThat(blocked.status()).isEqualTo(409);
    assertThat(blocked.code()).isEqualTo("PAYMENT_OUTCOME_UNKNOWN");

    awaitStatus(paymentId, "CANCELED", RESOLUTION);
    assertThat(SIM_A.engine().processed(Operation.CANCEL)).isEqualTo(1);
  }

  @Test
  void rejectedCaptureReturnsThePaymentToAuthorized() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL")));
    SIM_A.engine().script(Operation.CAPTURE, FaultMode.REJECT, 1);
    Response capture = capture(paymentId, key(), "10.00");
    assertThat(capture.status()).isEqualTo(201);
    assertThat(capture.json().path("status").asString()).isEqualTo("AUTHORIZED");
    assertThat(lastAttempt(capture.json()).path("outcome").asString()).isEqualTo("FAILED_DEFINITE");

    Response retried = capture(paymentId, key(), "10.00");
    assertThat(retried.json().path("status").asString()).isEqualTo("CAPTURED");
    assertThat(lastAttempt(retried.json()).path("processorIdempotencyKey").asString())
        .endsWith("_capture_2");
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);
  }

  private static JsonNode lastAttempt(JsonNode payment) {
    JsonNode attempts = payment.path("attempts");
    return attempts.get(attempts.size() - 1);
  }

  private static JsonNode firstAttempt(JsonNode payment, String operation) {
    for (JsonNode a : payment.path("attempts")) {
      if (a.path("operation").asString().equals(operation)) {
        return a;
      }
    }
    throw new AssertionError("no " + operation + " attempt");
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
