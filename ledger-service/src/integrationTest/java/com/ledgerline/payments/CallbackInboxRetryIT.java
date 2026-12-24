package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.payments.application.CallbackProcessingObserver;
import io.ledgerline.simulator.FaultMode;
import io.ledgerline.simulator.Operation;
import java.time.Duration;
import java.time.Instant;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Import;
import tools.jackson.databind.JsonNode;

/**
 * A callback whose processing fails is still acknowledged once stored, stays PENDING, and is
 * applied by the retry job.
 */
@Import(CallbackInboxRetryIT.Failures.class)
class CallbackInboxRetryIT extends CallbacksApiTest {

  /** Fails the next {@code n} callback processings. */
  static final class FailingObserver implements CallbackProcessingObserver {
    private final AtomicInteger remaining = new AtomicInteger();

    void failNext(int n) {
      remaining.set(n);
    }

    @Override
    public void beforeProcessing(UUID callbackId) {
      if (remaining.getAndUpdate(n -> Math.max(0, n - 1)) > 0) {
        throw new IllegalStateException("injected callback processing failure");
      }
    }
  }

  @TestConfiguration
  static class Failures {
    @Bean
    FailingObserver failingObserver() {
      return new FailingObserver();
    }
  }

  @Autowired FailingObserver failures;

  @Test
  void aCallbackWhoseProcessingFailsStaysPendingAndIsAppliedOnRetry() {
    PaymentFixture f = fixture(0, "0.00", null);
    Response created =
        createPayment(
            UUID.randomUUID().toString(),
            cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL"));
    UUID paymentId = id(created);
    SIM_A.engine().script(Operation.CAPTURE, FaultMode.TIMEOUT_AFTER, 1);
    Response capture = capture(paymentId, UUID.randomUUID().toString(), "10.00");
    assertThat(capture.json().path("status").asString()).isEqualTo("CAPTURE_UNKNOWN");
    failures.failNext(1);

    String eventId = "evt_" + UUID.randomUUID();
    Response sent =
        postCallback(
            "SIM-A",
            SIM_A_CALLBACK_SECRET,
            Instant.now(),
            callbackBody(eventId, "CAPTURE", "pay_" + paymentId + "_capture_1", "SUCCEEDED"));

    assertThat(sent.status()).as(sent.text()).isEqualTo(200);
    assertThat(sent.json().path("status").asString()).isEqualTo("PENDING");
    InboxRow stored = inboxEvent(eventId).get(0);
    assertThat(stored.status()).isEqualTo("PENDING");
    assertThat(stored.attempts()).isEqualTo(1);
    assertThat(stored.retryScheduled()).isTrue();
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("CAPTURE_UNKNOWN");

    long deadline = System.nanoTime() + Duration.ofSeconds(10).toNanos();
    JsonNode current = payment(paymentId);
    while (!current.path("status").asString().equals("CAPTURED")) {
      assertThat(System.nanoTime()).as("applied by the retry job").isLessThan(deadline);
      sleep(100);
      jobs.retryCallbacks();
      current = payment(paymentId);
    }

    InboxRow applied = inboxEvent(eventId).get(0);
    assertThat(applied.status()).isEqualTo("APPLIED");
    assertThat(applied.attempts()).isEqualTo(2);
    assertThat(applied.retryScheduled()).isFalse();
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);
    assertThat(current.path("events").findValuesAsString("cause")).contains("CALLBACK_SUCCEEDED");
    assertThat(current.path("attempts").findValuesAsString("kind")).doesNotContain("INQUIRY");
  }
}
