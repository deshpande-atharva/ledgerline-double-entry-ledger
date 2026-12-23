package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import io.ledgerline.simulator.Operation;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;

/** Happy paths of card and wallet payments, with their ledger effects. */
class PaymentFlowsIT extends PaymentsApiTest {

  @Test
  void automaticCardPaymentIsAuthorizedThenCapturedWithFee() {
    PaymentFixture f = fixture(290, "0.30", null);
    Response created =
        createPayment(key(), cardPayment(f.merchantId(), "100.00", "tok_visa_ok", "AUTOMATIC"));

    assertThat(created.status()).as(created.text()).isEqualTo(201);
    assertThat(created.headers().getLocation().toString()).isEqualTo("/v1/payments/" + id(created));
    assertThat(created.headers().getFirst("Idempotent-Replayed")).isEqualTo("false");
    JsonNode body = created.json();
    assertThat(body.path("status").asString()).isEqualTo("CAPTURED");
    assertThat(body.path("processorId").asString()).isEqualTo(f.simA().toString());
    assertThat(body.path("capturedAmount").path("amount").asString()).isEqualTo("100.00");
    assertThat(body.path("fee").path("amount").asString()).isEqualTo("3.20");
    assertThat(body.path("attempts")).hasSize(2);
    assertThat(body.path("attempts").get(0).path("operation").asString()).isEqualTo("AUTHORIZE");
    assertThat(body.path("attempts").get(1).path("operation").asString()).isEqualTo("CAPTURE");
    assertThat(body.path("events").findValuesAsString("toStatus"))
        .containsExactly("CREATED", "AUTHORIZING", "AUTHORIZED", "CAPTURING", "CAPTURED");

    assertThat(postedBalance(f.simAReceivable())).isEqualTo(10_000);
    assertThat(postedBalance(f.merchantPayable())).isEqualTo(9_680);
    assertThat(postedBalance(f.account("FEE_REVENUE"))).isEqualTo(320);
    assertThat(SIM_A.engine().processed(Operation.AUTHORIZE)).isEqualTo(1);
    assertThat(SIM_A.engine().processed(Operation.CAPTURE)).isEqualTo(1);
    assertThat(SIM_B.engine().received(Operation.AUTHORIZE)).isZero();
  }

  @Test
  void manualCardPaymentCapturesPartiallyOnce() {
    PaymentFixture f = fixture(0, "0.25", null);
    Response created =
        createPayment(key(), cardPayment(f.merchantId(), "50.00", "tok_visa_ok", "MANUAL"));
    assertThat(created.status()).as(created.text()).isEqualTo(201);
    assertThat(created.json().path("status").asString()).isEqualTo("AUTHORIZED");
    UUID paymentId = id(created);
    assertThat(postedBalance(f.simAReceivable())).isZero();

    Response captured = capture(paymentId, key(), "30.00");
    assertThat(captured.status()).as(captured.text()).isEqualTo(201);
    assertThat(captured.json().path("status").asString()).isEqualTo("CAPTURED");
    assertThat(captured.json().path("fee").path("amount").asString()).isEqualTo("0.25");
    assertThat(postedBalance(f.simAReceivable())).isEqualTo(3_000);
    assertThat(postedBalance(f.merchantPayable())).isEqualTo(2_975);

    Response again = capture(paymentId, key(), "10.00");
    assertThat(again.status()).isEqualTo(409);
    assertThat(again.code()).isEqualTo("PAYMENT_NOT_AUTHORIZED");
    assertThat(paymentTransactions(paymentId, "PAYMENT_CAPTURE")).isEqualTo(1);
  }

  @Test
  void captureAboveTheAuthorizedAmountIsRejected() {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "10.00", "tok_visa_ok", "MANUAL")));
    Response rejected = capture(paymentId, key(), "10.01");
    assertThat(rejected.status()).isEqualTo(422);
    assertThat(rejected.code()).isEqualTo("CAPTURE_EXCEEDS_AUTHORIZED");
    assertThat(SIM_A.engine().received(Operation.CAPTURE)).isZero();
  }

  @Test
  void cardPaymentCanBeCanceledWithoutLedgerEffect() {
    PaymentFixture f = fixture(100, "0.00", null);
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "20.00", "tok_visa_ok", "MANUAL")));
    Response canceled = cancel(paymentId, key());
    assertThat(canceled.status()).as(canceled.text()).isEqualTo(201);
    assertThat(canceled.json().path("status").asString()).isEqualTo("CANCELED");
    assertThat(postedBalance(f.simAReceivable())).isZero();
    assertThat(postedBalance(f.merchantPayable())).isZero();
    Response capture = capture(paymentId, key(), "1.00");
    assertThat(capture.code()).isEqualTo("PAYMENT_NOT_AUTHORIZED");
  }

  @Test
  void declinedCardPaymentHasNoLedgerEffect() {
    PaymentFixture f = fixture(100, "0.00", null);
    Response declined =
        createPayment(
            key(), cardPayment(f.merchantId(), "20.00", "tok_sim_authorize_decline", "AUTOMATIC"));
    assertThat(declined.status()).as(declined.text()).isEqualTo(201);
    assertThat(declined.json().path("status").asString()).isEqualTo("DECLINED");
    assertThat(declined.json().path("failureCode").asString()).isEqualTo("DECLINED_DO_NOT_HONOR");
    assertThat(SIM_A.engine().received(Operation.CAPTURE)).isZero();
    assertThat(postedBalance(f.simAReceivable())).isZero();
  }

  @Test
  void walletPaymentHoldsThenCapturesWithFee() {
    PaymentFixture f = fixture(250, "0.00", "100.00");
    Response created =
        createPayment(key(), walletPayment(f.merchantId(), "40.00", f.wallet(), "MANUAL"));
    assertThat(created.status()).as(created.text()).isEqualTo(201);
    assertThat(created.json().path("status").asString()).isEqualTo("AUTHORIZED");
    assertThat(created.json().path("holdId").isString()).isTrue();
    assertThat(availableBalance(f.wallet())).isEqualTo(6_000);

    Response captured = capture(id(created), key(), "40.00");
    assertThat(captured.status()).as(captured.text()).isEqualTo(201);
    assertThat(captured.json().path("status").asString()).isEqualTo("CAPTURED");
    assertThat(captured.json().path("fee").path("amount").asString()).isEqualTo("1.00");
    assertThat(postedBalance(f.wallet())).isEqualTo(6_000);
    assertThat(postedBalance(f.merchantPayable())).isEqualTo(3_900);
    assertThat(postedBalance(f.account("FEE_REVENUE"))).isEqualTo(100);
    assertThat(paymentTransactions(id(created), "PAYMENT_FEE")).isEqualTo(1);
  }

  @Test
  void automaticWalletPaymentCapturesAndCancelReleasesTheHold() {
    PaymentFixture f = fixture(0, "0.00", "100.00");
    Response automatic =
        createPayment(key(), walletPayment(f.merchantId(), "10.00", f.wallet(), "AUTOMATIC"));
    assertThat(automatic.json().path("status").asString()).isEqualTo("CAPTURED");
    assertThat(automatic.json().path("feeTransactionId").isNull()).isTrue();

    Response manual =
        createPayment(key(), walletPayment(f.merchantId(), "20.00", f.wallet(), "MANUAL"));
    assertThat(availableBalance(f.wallet())).isEqualTo(7_000);
    Response canceled = cancel(id(manual), key());
    assertThat(canceled.status()).as(canceled.text()).isEqualTo(201);
    assertThat(canceled.json().path("status").asString()).isEqualTo("CANCELED");
    assertThat(availableBalance(f.wallet())).isEqualTo(9_000);
  }

  @Test
  void walletPaymentBeyondTheBalanceIsDeclined() {
    PaymentFixture f = fixture(0, "0.00", "5.00");
    Response declined =
        createPayment(key(), walletPayment(f.merchantId(), "5.01", f.wallet(), "AUTOMATIC"));
    assertThat(declined.status()).as(declined.text()).isEqualTo(201);
    assertThat(declined.json().path("status").asString()).isEqualTo("DECLINED");
    assertThat(declined.json().path("failureCode").asString()).isEqualTo("INSUFFICIENT_FUNDS");
    assertThat(availableBalance(f.wallet())).isEqualTo(500);
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
