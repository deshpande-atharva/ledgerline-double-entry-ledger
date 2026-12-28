package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import io.ledgerline.simulator.CallbackMode;
import io.ledgerline.simulator.FaultMode;
import io.ledgerline.simulator.Operation;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import tools.jackson.databind.JsonNode;

/**
 * Signed processor callbacks: they resolve unknown outcomes through the same logic as an inquiry,
 * are stored durably before they are answered, are deduplicated by event id, never move a payment
 * backwards, never override a definite outcome, and are refused without storage when forged or
 * replayed.
 */
class ProcessorCallbacksIT extends CallbacksApiTest {

  private static final Duration AWAIT = Duration.ofSeconds(15);
  private static final Duration OUTSIDE_SKEW = Duration.ofSeconds(360);

  @Autowired MeterRegistry meters;
  @Autowired VerificationService verification;

  private UUID authorizedManually(PaymentFixture f) {
    Response created =
        createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL"));
    assertThat(created.json().path("status").asString()).isEqualTo("AUTHORIZED");
    return id(created);
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }

  private double callbacks(String status) {
    Counter counter =
        meters
            .find("ledger.payments.callbacks")
            .tag("processor", "SIM-A")
            .tag("status", status)
            .counter();
    return counter == null ? 0 : counter.count();
  }

  private static long attemptsOfKind(JsonNode payment, String kind) {
    long n = 0;
    for (JsonNode a : payment.path("attempts")) {
      if (a.path("kind").asString().equals(kind)) {
        n++;
      }
    }
    return n;
  }

  @Test
  void aCallbackResolvesAnUnknownCaptureWithoutAnyInquiry() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId = authorizedManually(f);
    enableCallbacks(1_500);
    SIM_A.engine().script(Operation.CAPTURE, FaultMode.TIMEOUT_AFTER, 1);

    Response capture = capture(paymentId, key(), "10.00");
    assertThat(capture.status()).isEqualTo(202);
    assertThat(capture.json().path("status").asString()).isEqualTo("CAPTURE_UNKNOWN");
    JsonNode captured = awaitStatusWithoutJobs(paymentId, "CAPTURED", AWAIT);

    assertThat(captured.path("events").findValuesAsString("cause"))
        .contains("CAPTURE_UNKNOWN", "CALLBACK_SUCCEEDED");
    assertThat(attemptsOfKind(captured, "INQUIRY")).isZero();
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);
    assertThat(SIM_A.engine().applied(Operation.CAPTURE)).isEqualTo(1);
    assertThat(inboxOf(paymentId)).extracting(InboxRow::status).containsExactly("APPLIED");
    assertThat(verify(f).violations()).isEmpty();
  }

  @Test
  void aCallbackResolvingAnUnknownAuthorizationCountsAsItsConfirmation() {
    PaymentFixture f = fixture(0, "0.00", null);
    enableCallbacks(1_500);
    SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.TIMEOUT_AFTER, 1);

    Response created =
        createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL"));
    assertThat(created.json().path("status").asString()).isEqualTo("AUTH_UNKNOWN");
    UUID paymentId = id(created);
    JsonNode authorized = awaitStatusWithoutJobs(paymentId, "AUTHORIZED", AWAIT);

    assertThat(authorized.path("events").findValuesAsString("cause"))
        .contains("CALLBACK_SUCCEEDED");
    assertThat(attemptsOfKind(authorized, "INQUIRY")).isZero();
    assertThat(verify(f).violations()).isEmpty();
  }

  @Test
  void aCallbackResolvesAnUnknownRefundAndPostsItOnce() {
    PaymentFixture f = fixture(0, "0.00", null);
    Response created =
        createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "AUTOMATIC"));
    UUID paymentId = id(created);
    assertThat(created.json().path("status").asString()).isEqualTo("CAPTURED");
    enableCallbacks(1_500);
    SIM_A.engine().script(Operation.REFUND, FaultMode.TIMEOUT_AFTER, 1);

    Response refund = refund(paymentId, key(), "4.00");
    assertThat(refund.status()).isEqualTo(202);
    assertThat(refund.json().path("status").asString()).isEqualTo("UNKNOWN");
    UUID refundId = id(refund);
    long deadline = System.nanoTime() + AWAIT.toNanos();
    while (!refundOf(refundId).path("status").asString().equals("SUCCEEDED")) {
      assertThat(System.nanoTime()).as("refund resolved by its callback").isLessThan(deadline);
      sleep(50);
    }

    assertThat(refundTransactions(paymentId)).isEqualTo(1);
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("PARTIALLY_REFUNDED");
    assertThat(payment(paymentId).path("events").findValuesAsString("cause"))
        .contains("CALLBACK_REFUND_SUCCEEDED");
    assertThat(postedBalance(f.merchantPayable())).isEqualTo(600);
    assertThat(inboxOf(paymentId)).extracting(InboxRow::status).containsExactly("APPLIED");
  }

  @Test
  void aRepeatedDeliveryIsStoredAsDuplicateWithoutEffect() {
    PaymentFixture f = fixture(0, "0.00", null);
    enableCallbacks(300);
    SIM_A.callbacks().script(CallbackMode.DUPLICATE, 1);
    double duplicatesBefore = callbacks("DUPLICATE");

    UUID paymentId = authorizedManually(f);
    List<InboxRow> effective =
        awaitInbox("payment_id = ?", paymentId, rows -> rows.size() == 1, AWAIT);
    List<InboxRow> deliveries =
        awaitInbox(
            "processor_event_id = ?", effective.get(0).eventId(), rows -> rows.size() == 2, AWAIT);

    assertThat(deliveries)
        .extracting(InboxRow::status)
        .containsExactlyInAnyOrder("NO_OP", "DUPLICATE");
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("AUTHORIZED");
    assertThat(SIM_A.engine().processed(Operation.AUTHORIZE)).isEqualTo(1);
    assertThat(callbacks("DUPLICATE")).isEqualTo(duplicatesBefore + 1);
  }

  @Test
  void aLateCallbackForAnEarlierOperationNeverMovesThePaymentBackwards() {
    PaymentFixture f = fixture(0, "0.00", null);
    enableCallbacks(0);
    SIM_A.callbacks().script(CallbackMode.HELD, 1);
    UUID paymentId = authorizedManually(f);
    assertThat(capture(paymentId, key(), "10.00").json().path("status").asString())
        .isEqualTo("CAPTURED");
    awaitInbox("payment_id = ?", paymentId, rows -> rows.size() == 1, AWAIT);
    int eventsBefore = payment(paymentId).path("events").size();

    SIM_A.callbacks().releaseHeld();
    List<InboxRow> rows = awaitInbox("payment_id = ?", paymentId, r -> r.size() == 2, AWAIT);

    assertThat(rows.get(1).status()).isEqualTo("NO_OP");
    JsonNode after = payment(paymentId);
    assertThat(after.path("status").asString()).isEqualTo("CAPTURED");
    assertThat(after.path("events").size()).isEqualTo(eventsBefore);
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);
  }

  @Test
  void aContradictingCallbackIsKeptForReviewWithoutChangingThePayment() {
    PaymentFixture f = fixture(0, "0.00", null);
    enableCallbacks(300);
    SIM_A.callbacks().script(CallbackMode.CONFLICTING, 1);
    double conflictsBefore = callbacks("CONFLICT");

    UUID paymentId = authorizedManually(f);
    List<InboxRow> rows = awaitInbox("payment_id = ?", paymentId, r -> r.size() == 1, AWAIT);

    assertThat(rows.get(0).status()).isEqualTo("CONFLICT");
    assertThat(callbacks("CONFLICT")).isEqualTo(conflictsBefore + 1);
    JsonNode payment = payment(paymentId);
    assertThat(payment.path("status").asString()).isEqualTo("AUTHORIZED");
    assertThat(payment.path("events").findValuesAsString("cause"))
        .doesNotContain("CALLBACK_FAILED_DEFINITE");
    assertThat(capture(paymentId, key(), "10.00").json().path("status").asString())
        .isEqualTo("CAPTURED");
  }

  @Test
  void forgedReplayedOrMalformedCallbacksAreRefusedWithoutStorage() {
    String eventId = "evt_" + UUID.randomUUID();
    String body = callbackBody(eventId, "CAPTURE", "pay_nothing_capture_1", "SUCCEEDED");
    Instant now = Instant.now();

    Response wrongSecret = postCallback("SIM-A", "not-the-shared-secret-at-all", now, body);
    Response stale = postCallback("SIM-A", SIM_A_CALLBACK_SECRET, now.minus(OUTSIDE_SKEW), body);
    Response future = postCallback("SIM-A", SIM_A_CALLBACK_SECRET, now.plus(OUTSIDE_SKEW), body);
    Response otherProcessor = postCallback("SIM-A", SIM_B_CALLBACK_SECRET, now, body);
    Response unknownCode = postCallback("SIM-Z", SIM_A_CALLBACK_SECRET, now, body);
    Response unsigned =
        call(
            org.springframework.http.HttpMethod.POST,
            "/v1/processor-callbacks/SIM-A",
            null,
            java.util.Map.of(),
            body);
    Response malformed =
        postCallback("SIM-A", SIM_A_CALLBACK_SECRET, now, body.replace("}", ",\"x\":1}"));
    Response tooLarge =
        postCallback(
            "SIM-A",
            SIM_A_CALLBACK_SECRET,
            now,
            body.replace("\"eventId\"", "\"pad\":\"" + "p".repeat(17_000) + "\",\"eventId\""));

    for (Response refused :
        List.of(wrongSecret, stale, future, otherProcessor, unknownCode, unsigned)) {
      assertThat(refused.status()).as(refused.text()).isEqualTo(401);
      assertThat(refused.json().path("code").asString()).isEqualTo("CALLBACK_SIGNATURE_INVALID");
    }
    assertThat(malformed.status()).as(malformed.text()).isEqualTo(400);
    assertThat(malformed.json().path("code").asString()).isEqualTo("CALLBACK_MALFORMED");
    assertThat(tooLarge.status()).as(tooLarge.text()).isEqualTo(413);
    assertThat(inboxEvent(eventId)).isEmpty();

    Response accepted = postCallback("SIM-A", SIM_A_CALLBACK_SECRET, now, body);
    assertThat(accepted.status()).as(accepted.text()).isEqualTo(200);
    assertThat(accepted.json().path("status").asString()).isEqualTo("UNMATCHED");
    assertThat(inboxEvent(eventId)).hasSize(1);
  }

  @Test
  void anUnmatchedCallbackIsRetriedOnlyWithinItsWindow() {
    String eventId = "evt_" + UUID.randomUUID();
    Response accepted =
        postCallback(
            "SIM-A",
            SIM_A_CALLBACK_SECRET,
            Instant.now(),
            callbackBody(eventId, "AUTHORIZE", "pay_never_sent_authorize_1", "SUCCEEDED"));
    assertThat(accepted.json().path("status").asString()).isEqualTo("UNMATCHED");
    assertThat(inboxEvent(eventId).get(0).retryScheduled()).isTrue();

    sleep(1_300);
    jobs.retryCallbacks();

    InboxRow row = inboxEvent(eventId).get(0);
    assertThat(row.status()).isEqualTo("UNMATCHED");
    assertThat(row.retryScheduled()).isFalse();
    assertThat(row.attempts()).isGreaterThanOrEqualTo(2);
  }

  @Test
  void callbacksRacingTheProcessorAnswersRecordEachOutcomeOnce() throws Exception {
    PaymentFixture f = fixture(0, "0.00", null);
    enableCallbacks(0);
    int payments = 24;
    ExecutorService pool = Executors.newFixedThreadPool(6);
    List<Future<Response>> created = new ArrayList<>();
    try {
      for (int i = 0; i < payments; i++) {
        created.add(
            pool.submit(() ->
                createPayment(
                    key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "AUTOMATIC"))));
      }
      List<UUID> ids = new ArrayList<>();
      for (Future<Response> response : created) {
        ids.add(id(response.get(30, TimeUnit.SECONDS)));
      }
      for (UUID id : ids) {
        awaitStatusWithoutJobs(id, "CAPTURED", AWAIT);
        List<InboxRow> rows = awaitInbox("payment_id = ?", id, r -> r.size() == 2, AWAIT);
        assertThat(rows)
            .extracting(InboxRow::status)
            .allMatch(s -> s.equals("APPLIED") || s.equals("NO_OP"));
        assertThat(paymentTransactions(id, "PAYMENT_CAPTURE")).isEqualTo(1);
      }
    } finally {
      pool.shutdownNow();
    }
    assertThat(SIM_A.engine().applied(Operation.CAPTURE)).isEqualTo(payments);
    assertThat(postedBalance(f.simAReceivable())).isEqualTo(payments * 1_000L);
  }

  private VerificationRun verify(PaymentFixture f) {
    return verification.run(
        LedgerId.of(f.ledger().ledgerId()), VerificationRun.Trigger.ON_DEMAND, null);
  }
}
