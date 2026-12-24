package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.security.Scope;
import io.ledgerline.simulator.FaultMode;
import io.ledgerline.simulator.Operation;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import java.time.Duration;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import tools.jackson.databind.JsonNode;

/**
 * Refunds of card and wallet payments: partial and full refunds, the cumulative limit including
 * refunds in progress, ledger effects only on confirmation, uncertain processor outcomes resolved
 * with the same processor, and idempotent replays.
 */
class RefundsIT extends PaymentsApiTest {

  @Autowired MeterRegistry registry;

  private static final Duration RESOLUTION = Duration.ofSeconds(15);

  @Test
  void cardPaymentIsRefundedInPartsThenInFullWithoutRefundingTheFee() {
    PaymentFixture f = fixture(100, "0.30", null);
    UUID paymentId = capturedCard(f, "10.00");

    Response first = refund(paymentId, key(), "4.00");
    assertThat(first.status()).as(first.text()).isEqualTo(201);
    assertThat(first.json().path("status").asString()).isEqualTo("SUCCEEDED");
    assertThat(first.json().path("amount").path("amount").asString()).isEqualTo("4.00");
    assertThat(first.headers().getFirst("Location")).isEqualTo("/v1/refunds/" + id(first));
    assertThat(first.json().path("refundTransactionId").isString()).isTrue();
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("PARTIALLY_REFUNDED");
    assertThat(postedBalance(f.simAReceivable())).isEqualTo(600);
    assertThat(postedBalance(f.merchantPayable())).isEqualTo(1_000 - 40 - 400);

    Response second = refund(paymentId, key(), "6.00");
    assertThat(second.status()).as(second.text()).isEqualTo(201);
    JsonNode refunded = payment(paymentId);
    assertThat(refunded.path("status").asString()).isEqualTo("REFUNDED");
    assertThat(refunded.path("refunds")).hasSize(2);
    assertThat(postedBalance(f.simAReceivable())).isZero();
    assertThat(postedBalance(f.merchantPayable())).isEqualTo(-40);
    assertThat(refundTransactions(paymentId)).isEqualTo(2);
    assertThat(SIM_A.engine().applied(Operation.REFUND)).isEqualTo(2);
    assertThat(refunded.path("events").findValuesAsString("cause"))
        .contains("REFUND_SENT", "REFUND_SUCCEEDED");

    Response more = refund(paymentId, key(), "0.01");
    assertThat(more.status()).isEqualTo(422);
    assertThat(more.code()).isEqualTo("REFUND_EXCEEDS_CAPTURED");
  }

  @Test
  void walletRefundCreditsTheWalletWithoutAProcessor() {
    PaymentFixture f = fixture(0, "0.25", "50.00");
    Response created =
        createPayment(key(), walletPayment(f.merchantId(), "20.00", f.wallet(), "AUTOMATIC"));
    UUID paymentId = id(created);
    assertThat(created.json().path("status").asString()).isEqualTo("CAPTURED");
    assertThat(postedBalance(f.wallet())).isEqualTo(3_000);

    Response refunded = refund(paymentId, key(), "5.00");
    assertThat(refunded.status()).as(refunded.text()).isEqualTo(201);
    assertThat(refunded.json().path("status").asString()).isEqualTo("SUCCEEDED");
    assertThat(postedBalance(f.wallet())).isEqualTo(3_500);
    assertThat(postedBalance(f.merchantPayable())).isEqualTo(2_000 - 25 - 500);
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("PARTIALLY_REFUNDED");
    assertThat(SIM_A.engine().received(Operation.REFUND)).isZero();
    assertThat(refundTransactions(paymentId)).isEqualTo(1);

    assertThat(refund(paymentId, key(), "15.00").status()).isEqualTo(201);
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("REFUNDED");
    assertThat(postedBalance(f.wallet())).isEqualTo(5_000);
  }

  @Test
  void refundIsLimitedToThePartiallyCapturedAmount() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL")));
    assertThat(capture(paymentId, key(), "6.00").status()).isEqualTo(201);
    double backstopBefore = refundLimitBackstops();

    Response over = refund(paymentId, key(), "6.01");
    assertThat(over.status()).isEqualTo(422);
    assertThat(over.code()).isEqualTo("REFUND_EXCEEDS_CAPTURED");
    assertThat(refundLimitBackstops())
        .as("the application rejects the refund before the database has to")
        .isEqualTo(backstopBefore);
    assertThat(count("SELECT count(*) FROM ledger.payment_refunds WHERE payment_id = ?", paymentId))
        .isZero();
    assertThat(SIM_A.engine().received(Operation.REFUND)).isZero();
    assertThat(refund(paymentId, key(), "6.00").status()).isEqualTo(201);
  }

  @Test
  void onlyACapturedPaymentIsRefundable() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID authorized =
        id(createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL")));
    Response notCaptured = refund(authorized, key(), "1.00");
    assertThat(notCaptured.status()).isEqualTo(409);
    assertThat(notCaptured.code()).isEqualTo("PAYMENT_NOT_REFUNDABLE");

    assertThat(cancel(authorized, key()).status()).isEqualTo(201);
    Response canceled = refund(authorized, key(), "1.00");
    assertThat(canceled.status()).isEqualTo(409);
    assertThat(canceled.code()).isEqualTo("PAYMENT_NOT_REFUNDABLE");

    UUID captured = capturedCard(f, "10.00");
    Response zero = refund(captured, key(), "0.00");
    assertThat(zero.status()).isEqualTo(422);
    assertThat(zero.code()).isEqualTo("INVALID_PAYMENT");
    Response euro =
        postWithKey(
            "/v1/payments/" + captured + "/refunds",
            admin,
            key(),
            "{\"amount\":{\"amount\":\"1.00\",\"currency\":\"EUR\"},\"reason\":\"x\"}");
    assertThat(euro.status()).isEqualTo(422);
    assertThat(euro.code()).isEqualTo("PAYMENT_CURRENCY_MISMATCH");
    Response noReason =
        postWithKey("/v1/payments/" + captured + "/refunds", admin, key(), amountBody("1.00"));
    assertThat(noReason.status()).isEqualTo(400);
  }

  @Test
  void captureStillUnknownBlocksRefunds() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL")));
    SIM_A.engine().script(Operation.CAPTURE, FaultMode.ERROR_AFTER, 1);
    assertThat(capture(paymentId, key(), "10.00").json().path("status").asString())
        .isEqualTo("CAPTURE_UNKNOWN");

    Response blocked = refund(paymentId, key(), "1.00");
    assertThat(blocked.status()).isEqualTo(409);
    assertThat(blocked.code()).isEqualTo("PAYMENT_OUTCOME_UNKNOWN");
  }

  @Test
  void timeoutAfterProcessingIsResolvedToExactlyOneRefundPosting() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId = capturedCard(f, "10.00");
    SIM_A.engine().script(Operation.REFUND, FaultMode.TIMEOUT_AFTER, 1);

    Response pending = refund(paymentId, key(), "7.00");
    assertThat(pending.status()).as(pending.text()).isEqualTo(202);
    assertThat(pending.json().path("status").asString()).isEqualTo("UNKNOWN");
    assertThat(refundTransactions(paymentId)).isZero();
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("CAPTURED");

    Response reserved = refund(paymentId, key(), "3.01");
    assertThat(reserved.status()).isEqualTo(422);
    assertThat(reserved.code()).isEqualTo("REFUND_EXCEEDS_CAPTURED");

    JsonNode resolved = awaitRefund(id(pending), "SUCCEEDED", RESOLUTION);
    assertThat(resolved.path("refundTransactionId").isString()).isTrue();
    assertThat(refundTransactions(paymentId)).isEqualTo(1);
    assertThat(SIM_A.engine().applied(Operation.REFUND)).isEqualTo(1);
    assertThat(SIM_B.engine().received(Operation.REFUND)).isZero();
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("PARTIALLY_REFUNDED");
    assertThat(postedBalance(f.simAReceivable())).isEqualTo(300);
  }

  @Test
  void definiteRejectionFailsTheRefundAndReleasesItsAmount() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId = capturedCard(f, "10.00");
    SIM_A.engine().script(Operation.REFUND, FaultMode.REJECT, 1);

    Response rejected = refund(paymentId, key(), "10.00");
    assertThat(rejected.status()).as(rejected.text()).isEqualTo(201);
    assertThat(rejected.json().path("status").asString()).isEqualTo("FAILED");
    assertThat(rejected.json().path("refundTransactionId").isNull()).isTrue();
    assertThat(refundTransactions(paymentId)).isZero();
    assertThat(postedBalance(f.simAReceivable())).isEqualTo(1_000);

    Response retried = refund(paymentId, key(), "10.00");
    assertThat(retried.json().path("status").asString()).isEqualTo("SUCCEEDED");
    assertThat(payment(paymentId).path("status").asString()).isEqualTo("REFUNDED");
  }

  @Test
  void refundLostBeforeProcessingIsResentUnderTheSameKeyAfterTheSettleWindow() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId = capturedCard(f, "10.00");
    SIM_A.engine().script(Operation.REFUND, FaultMode.ERROR_BEFORE, 1);

    Response pending = refund(paymentId, key(), "2.50");
    assertThat(pending.json().path("status").asString()).isEqualTo("UNKNOWN");
    awaitRefund(id(pending), "SUCCEEDED", RESOLUTION);

    JsonNode attempts = payment(paymentId).path("attempts");
    String refundKey = null;
    for (JsonNode a : attempts) {
      if (a.path("operation").asString().equals("REFUND")) {
        assertThat(a.path("refundId").asString()).isEqualTo(id(pending).toString());
        refundKey = a.path("processorIdempotencyKey").asString();
      }
    }
    assertThat(refundKey).isEqualTo("pay_" + paymentId + "_refund_" + id(pending) + "_1");
    assertThat(SIM_A.engine().submittedWithKey(refundKey)).isEqualTo(2);
    assertThat(SIM_A.engine().applied(Operation.REFUND)).isEqualTo(1);
    assertThat(refundTransactions(paymentId)).isEqualTo(1);
  }

  @Test
  void replayReturnsTheRefundWithoutRefundingAgain() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId = capturedCard(f, "10.00");
    String key = key();
    Response first = refund(paymentId, key, "4.00");
    Response replay = refund(paymentId, key, "4.00");

    assertThat(replay.status()).isEqualTo(201);
    assertThat(replay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(first.headers().getFirst("Idempotent-Replayed")).isEqualTo("false");
    assertThat(id(replay)).isEqualTo(id(first));
    assertThat(replay.headers().getFirst("Location"))
        .isEqualTo(first.headers().getFirst("Location"));
    assertThat(SIM_A.engine().received(Operation.REFUND)).isEqualTo(1);
    assertThat(refundTransactions(paymentId)).isEqualTo(1);

    Response changed = refund(paymentId, key, "5.00");
    assertThat(changed.status()).isEqualTo(422);
    assertThat(changed.code()).isEqualTo("IDEMPOTENCY_KEY_REUSED");
    Response otherOperation = capture(paymentId, key, "4.00");
    assertThat(otherOperation.status()).isEqualTo(422);
    assertThat(otherOperation.code()).isEqualTo("IDEMPOTENCY_KEY_REUSED");
  }

  @Test
  void refundsAreScopedToTheKeysLedgerAndScope() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId = capturedCard(f, "10.00");
    UUID refundId = id(refund(paymentId, key(), "1.00"));

    String otherLedger =
        issueKeyForLedger(
                createLedger(admin, "USD").ledgerId(), Scope.LEDGER_READ, Scope.LEDGER_POST)
            .token();
    assertThat(get("/v1/refunds/" + refundId, otherLedger).status()).isEqualTo(404);
    assertThat(
            postWithKey(
                    "/v1/payments/" + paymentId + "/refunds",
                    otherLedger,
                    key(),
                    refundBody("1.00", "x"))
                .status())
        .isEqualTo(404);
    String readOnly = issueKey(Scope.LEDGER_READ);
    assertThat(
            postWithKey(
                    "/v1/payments/" + paymentId + "/refunds",
                    readOnly,
                    key(),
                    refundBody("1.00", "x"))
                .status())
        .isEqualTo(403);
    assertThat(get("/v1/refunds/" + refundId, readOnly).status()).isEqualTo(200);
    assertThat(get("/v1/refunds/" + UUID.randomUUID(), admin).code()).isEqualTo("NOT_FOUND");
    assertThat(
            postWithKey(
                    "/v1/payments/" + paymentId + "/refunds", admin, null, refundBody("1.00", "x"))
                .status())
        .isEqualTo(400);
  }

  private double refundLimitBackstops() {
    Counter counter =
        registry
            .find("ledger.database.backstop.rejections")
            .tag("constraint", "payment_refunds_consistent_with_payment")
            .tag("mapped", "true")
            .counter();
    return counter == null ? 0 : counter.count();
  }

  private UUID capturedCard(PaymentFixture f, String amount) {
    Response created =
        createPayment(key(), cardPayment(f.merchantId(), amount, "tok_visa_ok", "AUTOMATIC"));
    assertThat(created.json().path("status").asString()).as(created.text()).isEqualTo("CAPTURED");
    return id(created);
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
