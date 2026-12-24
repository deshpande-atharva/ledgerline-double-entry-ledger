package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.security.Scope;
import java.util.UUID;
import org.junit.jupiter.api.Test;

/** Validation, error codes and scopes of the payment, merchant and processor endpoints. */
class PaymentApiErrorsIT extends PaymentsApiTest {

  @Test
  void paymentRequestsAreValidated() {
    PaymentFixture f = fixture(0, "0.00", "10.00");
    assertThat(createPayment(null, cardPayment(f.merchantId(), "1.00", "tok_ok", "MANUAL")).code())
        .isEqualTo("IDEMPOTENCY_KEY_REQUIRED");
    assertThat(
            createPayment(
                    key(),
                    cardPayment(f.merchantId(), "1.00", "tok_ok", "MANUAL")
                        .replace("\"USD\"", "\"EUR\""))
                .code())
        .isEqualTo("PAYMENT_CURRENCY_MISMATCH");
    Response cardNumber =
        createPayment(key(), cardPayment(f.merchantId(), "1.00", "tok_1234567890123456", "MANUAL"));
    assertThat(cardNumber.status()).isEqualTo(422);
    assertThat(cardNumber.code()).isEqualTo("INVALID_PAYMENT");
    Response walletWithToken =
        createPayment(
            key(),
            withField(
                walletPayment(f.merchantId(), "1.00", f.wallet(), "MANUAL"),
                "\"cardToken\":\"tok_ok\""));
    assertThat(walletWithToken.code()).isEqualTo("INVALID_PAYMENT");
    Response foreignWallet =
        createPayment(
            key(),
            walletPayment(
                f.merchantId(),
                "1.00",
                createLedger(admin, "USD").account("CUSTOMER_WALLETS"),
                "MANUAL"));
    assertThat(foreignWallet.code()).isEqualTo("WALLET_ACCOUNT_INVALID");
    Response number =
        createPayment(
            key(),
            cardPayment(f.merchantId(), "1.00", "tok_ok", "MANUAL")
                .replace("\"amount\":\"1.00\"", "\"amount\":1.00"));
    assertThat(number.status()).isEqualTo(400);
    Response unknownField =
        createPayment(
            key(), withField(cardPayment(f.merchantId(), "1.00", "tok_ok", "MANUAL"), "\"x\":1"));
    assertThat(unknownField.status()).isEqualTo(400);
    Response precision =
        createPayment(key(), cardPayment(f.merchantId(), "1.001", "tok_ok", "MANUAL"));
    assertThat(precision.code()).isEqualTo("INVALID_AMOUNT_FORMAT");
    Response missingMerchant =
        createPayment(key(), cardPayment(UUID.randomUUID(), "1.00", "tok_ok", "MANUAL"));
    assertThat(missingMerchant.status()).isEqualTo(404);
    assertThat(get("/v1/payments/" + UUID.randomUUID(), admin).status()).isEqualTo(404);
  }

  @Test
  void paymentEndpointsRequireTheirScopes() {
    PaymentFixture f = fixture(0, "0.00", null);
    String reader = issueKey(Scope.LEDGER_READ);
    Response forbidden =
        postWithKey(
            "/v1/payments", reader, key(), cardPayment(f.merchantId(), "1.00", "tok_ok", "MANUAL"));
    assertThat(forbidden.status()).isEqualTo(403);
    UUID paymentId =
        id(createPayment(key(), cardPayment(f.merchantId(), "1.00", "tok_ok", "MANUAL")));
    assertThat(get("/v1/payments/" + paymentId, reader).status()).isEqualTo(200);
    assertThat(postWithKey("/v1/payments/" + paymentId + "/cancel", reader, key(), null).status())
        .isEqualTo(403);
    String poster = issueKey(Scope.LEDGER_READ, Scope.LEDGER_POST);
    Response merchant =
        post(
            "/v1/ledgers/" + f.ledger().ledgerId() + "/merchants",
            poster,
            "{\"code\":\"M2\",\"name\":\"m\",\"currency\":\"USD\",\"feeBps\":0,"
                + "\"feeFixed\":{\"amount\":\"0\",\"currency\":\"USD\"}}");
    assertThat(merchant.status()).isEqualTo(403);
    assertThat(get("/v1/payments/" + paymentId, null).status()).isEqualTo(401);
  }

  @Test
  void merchantsAndProcessorsAreValidatedAndUniquePerLedger() {
    PaymentFixture f = fixture(0, "0.00", null);
    String path = "/v1/ledgers/" + f.ledger().ledgerId() + "/merchants";
    Response duplicate =
        post(
            path,
            admin,
            "{\"code\":\"M1\",\"name\":\"again\",\"currency\":\"USD\",\"feeBps\":0,"
                + "\"feeFixed\":{\"amount\":\"0\",\"currency\":\"USD\"}}");
    assertThat(duplicate.status()).isEqualTo(409);
    assertThat(duplicate.code()).isEqualTo("DUPLICATE_MERCHANT_CODE");
    Response feeCurrency =
        post(
            path,
            admin,
            "{\"code\":\"M3\",\"name\":\"m\",\"currency\":\"USD\",\"feeBps\":0,"
                + "\"feeFixed\":{\"amount\":\"0.10\",\"currency\":\"EUR\"}}");
    assertThat(feeCurrency.code()).isEqualTo("INVALID_MERCHANT");
    Response bps =
        post(
            path,
            admin,
            "{\"code\":\"M4\",\"name\":\"m\",\"currency\":\"USD\",\"feeBps\":10001,"
                + "\"feeFixed\":{\"amount\":\"0\",\"currency\":\"USD\"}}");
    assertThat(bps.status()).isEqualTo(400);

    String processors = "/v1/ledgers/" + f.ledger().ledgerId() + "/processors";
    Response duplicateProcessor =
        post(
            processors,
            admin,
            "{\"integrationCode\":\"SIM-A\",\"currency\":\"USD\",\"priority\":5,"
                + "\"enabled\":true}");
    assertThat(duplicateProcessor.code()).isEqualTo("DUPLICATE_PROCESSOR_CODE");
    Response unknownIntegration =
        post(
            processors,
            admin,
            "{\"integrationCode\":\"NOT-REGISTERED\",\"currency\":\"USD\",\"priority\":5,"
                + "\"enabled\":true}");
    assertThat(unknownIntegration.status()).isEqualTo(422);
    assertThat(unknownIntegration.code()).isEqualTo("PROCESSOR_INTEGRATION_NOT_FOUND");
    Response badUrl =
        post(
            "/v1/processor-integrations",
            admin,
            "{\"code\":\"P9\",\"baseUrl\":\"ftp://x\",\"enabled\":true}");
    assertThat(badUrl.code()).isEqualTo("INVALID_PROCESSOR_INTEGRATION");
    Response duplicateIntegration =
        post(
            "/v1/processor-integrations",
            admin,
            "{\"code\":\"SIM-A\",\"baseUrl\":\"http://localhost:1\",\"enabled\":true}");
    assertThat(duplicateIntegration.status()).isEqualTo(409);
    assertThat(duplicateIntegration.code()).isEqualTo("DUPLICATE_PROCESSOR_INTEGRATION");
    String restricted =
        issueKeyForLedger(f.ledger().ledgerId(), com.ledgerline.security.Scope.LEDGER_ADMIN)
            .token();
    Response fromRestrictedKey =
        post(
            "/v1/processor-integrations",
            restricted,
            "{\"code\":\"P10\",\"baseUrl\":\"http://localhost:1\",\"enabled\":true}");
    assertThat(fromRestrictedKey.status()).isEqualTo(403);
    assertThat(fromRestrictedKey.code()).isEqualTo("LEDGER_RESTRICTED_KEY");
    assertThat(get("/v1/processor-integrations/SIM-A", restricted).status()).isEqualTo(403);
    assertThat(
            get(
                    "/v1/processor-integrations/SIM-A",
                    issueKey(com.ledgerline.security.Scope.LEDGER_READ))
                .status())
        .isEqualTo(403);
    assertThat(get("/v1/processors/" + f.simA(), admin).json().path("code").asString())
        .isEqualTo("SIM-A");
  }

  @Test
  void disabledProcessorsAreNeverRoutedTo() {
    LedgerFixture ledger = createLedger(admin, "USD");
    Response merchant =
        post(
            "/v1/ledgers/" + ledger.ledgerId() + "/merchants",
            admin,
            "{\"code\":\"M1\",\"name\":\"m\",\"currency\":\"USD\",\"feeBps\":0,"
                + "\"feeFixed\":{\"amount\":\"0\",\"currency\":\"USD\"}}");
    integration("OFF", SIM_A.url());
    post(
        "/v1/ledgers/" + ledger.ledgerId() + "/processors",
        admin,
        "{\"integrationCode\":\"OFF\",\"currency\":\"USD\",\"priority\":0,\"enabled\":false}");
    Response payment = createPayment(key(), cardPayment(id(merchant), "1.00", "tok_ok", "MANUAL"));
    assertThat(payment.status()).isEqualTo(503);
    assertThat(payment.code()).isEqualTo("NO_PROCESSOR_AVAILABLE");
    assertThat(SIM_A.engine().received(io.ledgerline.simulator.Operation.AUTHORIZE)).isZero();
  }

  private static String withField(String body, String field) {
    return body.substring(0, body.length() - 1) + "," + field + "}";
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
