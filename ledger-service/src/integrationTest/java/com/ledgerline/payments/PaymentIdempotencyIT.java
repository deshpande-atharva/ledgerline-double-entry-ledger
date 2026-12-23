package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.security.IssuedApiKey;
import com.ledgerline.security.Scope;
import io.ledgerline.simulator.FaultMode;
import io.ledgerline.simulator.Operation;
import java.time.Duration;
import java.util.UUID;
import org.junit.jupiter.api.Test;

/**
 * Payment idempotency: a replay never re-executes and returns the payment's current state with the
 * same Location; a key reused for a different request is rejected; keys are scoped per API key.
 */
class PaymentIdempotencyIT extends PaymentsApiTest {

  @Test
  void replaysOfCreateCaptureAndCancelNeverReExecute() {
    PaymentFixture f = fixture(0, "0.00", null);
    String createKey = key();
    String body = cardPayment(f.merchantId(), "12.00", "tok_visa_ok", "MANUAL");
    Response created = createPayment(createKey, body);
    Response replayed = createPayment(createKey, body);

    assertThat(replayed.status()).isEqualTo(201);
    assertThat(replayed.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(replayed.headers().getLocation()).isEqualTo(created.headers().getLocation());
    assertThat(id(replayed)).isEqualTo(id(created));
    assertThat(SIM_A.engine().received(Operation.AUTHORIZE)).isEqualTo(1);

    UUID paymentId = id(created);
    String captureKey = key();
    Response captured = capture(paymentId, captureKey, "12.00");
    assertThat(captured.json().path("status").asString()).isEqualTo("CAPTURED");
    Response captureReplay = capture(paymentId, captureKey, "12.00");
    assertThat(captureReplay.status()).isEqualTo(201);
    assertThat(captureReplay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(captureReplay.json().path("status").asString()).isEqualTo("CAPTURED");
    assertThat(SIM_A.engine().received(Operation.CAPTURE)).isEqualTo(1);
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);

    Response createReplayAfterCapture = createPayment(createKey, body);
    assertThat(createReplayAfterCapture.json().path("status").asString()).isEqualTo("CAPTURED");

    UUID second =
        id(createPayment(key(), cardPayment(f.merchantId(), "3.00", "tok_visa_ok", "MANUAL")));
    String cancelKey = key();
    assertThat(cancel(second, cancelKey).json().path("status").asString()).isEqualTo("CANCELED");
    Response cancelReplay = cancel(second, cancelKey);
    assertThat(cancelReplay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(SIM_A.engine().received(Operation.CANCEL)).isEqualTo(1);
  }

  @Test
  void keyReusedForADifferentRequestOrOperationIsRejected() {
    PaymentFixture f = fixture(0, "0.00", null);
    String key = key();
    UUID paymentId =
        id(createPayment(key, cardPayment(f.merchantId(), "12.00", "tok_visa_ok", "MANUAL")));

    Response differentBody =
        createPayment(key, cardPayment(f.merchantId(), "12.01", "tok_visa_ok", "MANUAL"));
    assertThat(differentBody.status()).isEqualTo(422);
    assertThat(differentBody.code()).isEqualTo("IDEMPOTENCY_KEY_REUSED");

    Response otherOperation = capture(paymentId, key, "12.00");
    assertThat(otherOperation.status()).isEqualTo(422);
    assertThat(otherOperation.code()).isEqualTo("IDEMPOTENCY_KEY_REUSED");

    String captureKey = key();
    capture(paymentId, captureKey, "5.00");
    Response differentAmount = capture(paymentId, captureKey, "6.00");
    assertThat(differentAmount.code()).isEqualTo("IDEMPOTENCY_KEY_REUSED");
    assertThat(SIM_A.engine().received(Operation.AUTHORIZE)).isEqualTo(1);
    assertThat(SIM_A.engine().received(Operation.CAPTURE)).isEqualTo(1);
  }

  @Test
  void ledgerKeyAndPaymentKeyNamespacesAreIndependentAndKeysArePerApiKey() {
    PaymentFixture f = fixture(0, "0.00", null);
    String shared = key();
    String body = cardPayment(f.merchantId(), "2.00", "tok_visa_ok", "MANUAL");
    Response first = createPayment(shared, body);
    String other = issueKey(Scope.LEDGER_READ, Scope.LEDGER_POST);
    Response second = postWithKey("/v1/payments", other, shared, body);
    assertThat(second.status()).isEqualTo(201);
    assertThat(second.headers().getFirst("Idempotent-Replayed")).isEqualTo("false");
    assertThat(id(second)).isNotEqualTo(id(first));
    assertThat(second.json().path("createdBy").asString())
        .isNotEqualTo(first.json().path("createdBy").asString());
  }

  @Test
  void aFailedRequestLeavesTheKeyFreeForARetry() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "2.00", "tok_visa_ok", "MANUAL")));
    String key = key();
    Response tooMuch = capture(paymentId, key, "2.01");
    assertThat(tooMuch.code()).isEqualTo("CAPTURE_EXCEEDS_AUTHORIZED");
    Response retried = capture(paymentId, key, "2.01");
    assertThat(retried.code()).isEqualTo("CAPTURE_EXCEEDS_AUTHORIZED");
    assertThat(
            count(
                "SELECT count(*) FROM ledger.payment_idempotency_keys WHERE idempotency_key = ?",
                key))
        .isZero();
  }

  @Test
  void replayOfAnUnknownPaymentAsksTheSameProcessor() {
    PaymentFixture f = fixture(0, "0.00", null);
    SIM_A.engine().script(Operation.AUTHORIZE, FaultMode.ERROR_AFTER, 1);
    String key = key();
    String body = cardPayment(f.merchantId(), "8.00", "tok_visa_ok", "AUTOMATIC");
    Response created = createPayment(key, body);
    assertThat(created.json().path("status").asString()).isEqualTo("AUTH_UNKNOWN");

    Response replay = createPayment(key, body);
    assertThat(replay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(replay.status()).isEqualTo(201);
    assertThat(replay.json().path("status").asString()).isEqualTo("CAPTURED");
    assertThat(SIM_A.engine().processed(Operation.AUTHORIZE)).isEqualTo(1);
    assertThat(SIM_A.engine().replays()).isZero();
    assertThat(paymentTransactions(id(created), "PAYMENT_CAPTURE")).isEqualTo(1);
    awaitStatus(id(created), "CAPTURED", Duration.ofSeconds(1));
  }

  @Test
  void ledgerScopedKeysSeeOtherLedgersPaymentsAsMissing() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "2.00", "tok_visa_ok", "MANUAL")));
    LedgerFixture otherLedger = createLedger(admin, "USD");
    IssuedApiKey scoped =
        issueKeyForLedger(otherLedger.ledgerId(), Scope.LEDGER_READ, Scope.LEDGER_POST);

    assertThat(get("/v1/payments/" + paymentId, scoped.token()).status()).isEqualTo(404);
    assertThat(get("/v1/merchants/" + f.merchantId(), scoped.token()).status()).isEqualTo(404);
    Response create =
        postWithKey(
            "/v1/payments",
            scoped.token(),
            key(),
            cardPayment(f.merchantId(), "1.00", "tok_visa_ok", "MANUAL"));
    assertThat(create.status()).isEqualTo(404);
    Response capture =
        postWithKey(
            "/v1/payments/" + paymentId + "/capture", scoped.token(), key(), amountBody("1.00"));
    assertThat(capture.status()).isEqualTo(404);
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
