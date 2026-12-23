package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import io.ledgerline.simulator.FaultMode;
import io.ledgerline.simulator.Operation;
import io.ledgerline.simulator.SimulatorSettings;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;

/**
 * With the processor's duplicate protection switched off, a capture is applied exactly once because
 * the client itself never re-sends an operation the processor may have applied: it asks first, and
 * re-sends only when the processor has no record after the settle window. The simulator's own
 * counters are the evidence; its capture state check alone would hide a duplicate send, so the
 * tests also assert how many requests reached processing under the capture key.
 */
class SingleApplicationWithoutProcessorDedupIT extends PaymentsApiTest {

  @BeforeEach
  void disableDuplicateProtection() {
    SIM_A.engine().configure(SimulatorSettings.DEFAULT.withDuplicateProtection(false));
  }

  @Test
  void captureTimingOutAfterProcessingIsFoundByInquiryAndNeverResent() {
    assertCapturedOnceWithoutResend(FaultMode.TIMEOUT_AFTER);
  }

  @Test
  void captureFailingAfterProcessingIsFoundByInquiryAndNeverResent() {
    assertCapturedOnceWithoutResend(FaultMode.ERROR_AFTER);
  }

  @Test
  void captureLostBeforeProcessingIsResentOnceAfterTheSettleWindow() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId = authorized(f);
    SIM_A.engine().script(Operation.CAPTURE, FaultMode.ERROR_BEFORE, 1);

    Response capture = capture(paymentId, UUID.randomUUID().toString(), "10.00");
    assertThat(capture.json().path("status").asString()).isEqualTo("CAPTURE_UNKNOWN");
    JsonNode captured = awaitStatus(paymentId, "CAPTURED", Duration.ofSeconds(20));

    String captureKey = captureKey(captured);
    assertThat(SIM_A.engine().submittedWithKey(captureKey)).isEqualTo(2);
    assertThat(SIM_A.engine().processedWithKey(captureKey)).isEqualTo(1);
    assertThat(SIM_A.engine().applied(Operation.CAPTURE)).isEqualTo(1);
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);
    assertThat(captureSends(captured)).isEqualTo(2);
  }

  @Test
  void concurrentClientRetriesWithOneKeySendTheCaptureOnce() throws Exception {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId = authorized(f);
    String clientKey = UUID.randomUUID().toString();
    int clients = 12;
    CountDownLatch start = new CountDownLatch(1);
    ExecutorService pool = Executors.newFixedThreadPool(clients);
    List<Future<Response>> responses = new ArrayList<>();
    try {
      for (int i = 0; i < clients; i++) {
        Callable<Response> retry =
            () -> {
              start.await();
              return capture(paymentId, clientKey, "10.00");
            };
        responses.add(pool.submit(retry));
      }
      start.countDown();
      for (Future<Response> response : responses) {
        int status = response.get(30, TimeUnit.SECONDS).status();
        assertThat(status).isIn(201, 202);
      }
    } finally {
      pool.shutdownNow();
    }
    JsonNode captured = awaitStatus(paymentId, "CAPTURED", Duration.ofSeconds(10));

    String captureKey = captureKey(captured);
    assertThat(SIM_A.engine().submittedWithKey(captureKey)).isEqualTo(1);
    assertThat(SIM_A.engine().received(Operation.CAPTURE)).isEqualTo(1);
    assertThat(SIM_A.engine().applied(Operation.CAPTURE)).isEqualTo(1);
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);
  }

  private void assertCapturedOnceWithoutResend(FaultMode fault) {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId = authorized(f);
    SIM_A.engine().script(Operation.CAPTURE, fault, 1);

    Response capture = capture(paymentId, UUID.randomUUID().toString(), "10.00");
    assertThat(capture.status()).isEqualTo(202);
    assertThat(capture.json().path("status").asString()).isEqualTo("CAPTURE_UNKNOWN");
    JsonNode captured = awaitStatus(paymentId, "CAPTURED", Duration.ofSeconds(15));

    String captureKey = captureKey(captured);
    assertThat(SIM_A.engine().submittedWithKey(captureKey)).isEqualTo(1);
    assertThat(SIM_A.engine().processedWithKey(captureKey)).isEqualTo(1);
    assertThat(SIM_A.engine().applied(Operation.CAPTURE)).isEqualTo(1);
    assertThat(SIM_A.engine().received(Operation.INQUIRY)).isPositive();
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);
    assertThat(captureSends(captured)).isEqualTo(1);
  }

  private UUID authorized(PaymentFixture f) {
    Response created =
        createPayment(
            UUID.randomUUID().toString(),
            cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL"));
    assertThat(created.json().path("status").asString()).isEqualTo("AUTHORIZED");
    return id(created);
  }

  private static String captureKey(JsonNode payment) {
    for (JsonNode attempt : payment.path("attempts")) {
      if (attempt.path("operation").asString().equals("CAPTURE")) {
        return attempt.path("processorIdempotencyKey").asString();
      }
    }
    throw new AssertionError("no capture attempt: " + payment);
  }

  private static long captureSends(JsonNode payment) {
    long sends = 0;
    for (JsonNode attempt : payment.path("attempts")) {
      if (attempt.path("operation").asString().equals("CAPTURE")
          && attempt.path("kind").asString().equals("SEND")) {
        sends++;
      }
    }
    return sends;
  }
}
