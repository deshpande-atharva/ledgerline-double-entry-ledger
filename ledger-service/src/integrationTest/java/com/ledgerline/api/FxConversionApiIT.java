package com.ledgerline.api;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ApiIntegrationTest;
import com.ledgerline.security.IssuedApiKey;
import com.ledgerline.security.Scope;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.http.HttpMethod;
import tools.jackson.databind.JsonNode;

class FxConversionApiIT extends ApiIntegrationTest {

  private String token;
  private LedgerFixture usd;
  private String eurWallet;

  @BeforeEach
  void setUp() {
    token = allScopesKey();
    usd = createLedger(token, "USD");
    eurWallet = createAccount("WALLET_EUR", "LIABILITY", "CREDIT", "EUR", false, null);
    createAccount("FX_POSITION_EUR", "ASSET", "DEBIT", "EUR", true, "FX_POSITION");
    Response funded =
        postTransaction(
            usd.ledgerId(),
            token,
            UUID.randomUUID().toString(),
            transfer(usd.account("BANK_CASH"), usdWallet(), "100.00", "USD"));
    assertThat(funded.status()).as(funded.text()).isEqualTo(201);
  }

  @Test
  void conversionIsCreatedReadAndReportedInFxPositions() {
    Response created =
        convert(UUID.randomUUID().toString(), body(usdWallet(), eurWallet, "10.00", "1.0845"));

    assertThat(created.status()).as(created.text()).isEqualTo(201);
    JsonNode c = created.json();
    String id = c.path("id").asString();
    assertThat(created.headers().getLocation()).hasPath("/v1/fx-conversions/" + id);
    assertThat(c.path("sourceAmount").path("amount").asString()).isEqualTo("10.00");
    assertThat(c.path("targetAmount").path("amount").asString()).isEqualTo("10.84");
    assertThat(c.path("targetAmount").path("currency").asString()).isEqualTo("EUR");
    assertThat(c.path("rate").asString()).isEqualTo("1.0845");
    assertThat(c.path("unroundedTargetMinor").asString()).isEqualTo("1084.5");
    assertThat(c.path("residualMinor").asString()).isEqualTo("0.5");
    assertThat(c.path("roundingMode").asString()).isEqualTo("HALF_EVEN");
    assertThat(c.path("rateSource").asString()).isEqualTo("treasury-desk");
    assertThat(c.path("quoteReference").asString()).isEqualTo("quote-1");

    Response read = get("/v1/fx-conversions/" + id, token);
    assertThat(read.status()).isEqualTo(200);
    assertThat(read.json()).isEqualTo(c);

    Response transaction = get("/v1/transactions/" + c.path("transactionId").asString(), token);
    assertThat(transaction.json().path("kind").asString()).isEqualTo("FX_CONVERSION");
    assertThat(transaction.json().path("entries")).hasSize(4);

    assertThat(positions()).containsEntry("USD", "-10.00").containsEntry("EUR", "10.84");
    assertThat(balance(eurWallet)).isEqualTo("10.84");
    assertThat(balance(usdWallet().toString())).isEqualTo("90.00");
  }

  @Test
  void replayReturnsTheSameBodyAndLocationAndKeysCannotBeReused() {
    String key = UUID.randomUUID().toString();
    String body = body(usdWallet(), eurWallet, "1.00", "0.9213");

    Response first = convert(key, body);
    Response replay = convert(key, body);

    assertThat(first.status()).as(first.text()).isEqualTo(201);
    assertThat(replay.status()).isEqualTo(201);
    assertThat(replay.body()).isEqualTo(first.body());
    assertThat(replay.headers().getLocation()).isEqualTo(first.headers().getLocation());
    assertThat(replay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(balance(usdWallet().toString())).isEqualTo("99.00");

    Response changed = convert(key, body(usdWallet(), eurWallet, "2.00", "0.9213"));
    assertThat(changed.status()).isEqualTo(422);
    assertThat(changed.code()).isEqualTo("IDEMPOTENCY_KEY_REUSED");

    Response otherOperation =
        call(
            HttpMethod.POST,
            "/v1/ledgers/" + usd.ledgerId() + "/holds",
            token,
            Map.of("Idempotency-Key", key),
            """
            {"sourceAccountId":"%s","destinationAccountId":"%s",\
            "amount":{"amount":"1.00","currency":"USD"},"expiresAt":"%s"}\
            """
                .formatted(
                    usdWallet(),
                    usd.account("MERCHANT_PAYABLE"),
                    Instant.now().plus(1, ChronoUnit.HOURS)));
    assertThat(otherOperation.status()).isEqualTo(422);
    assertThat(otherOperation.code()).isEqualTo("IDEMPOTENCY_KEY_REUSED");
  }

  @Test
  void scopesAndLedgerRestrictionsApply() {
    Response created =
        convert(UUID.randomUUID().toString(), body(usdWallet(), eurWallet, "1.00", "1"));
    String id = created.json().path("id").asString();
    String readOnly = issueKey(Scope.LEDGER_READ);

    Response forbidden =
        call(
            HttpMethod.POST,
            path(),
            readOnly,
            Map.of("Idempotency-Key", UUID.randomUUID().toString()),
            body(usdWallet(), eurWallet, "1.00", "1"));
    assertThat(forbidden.status()).isEqualTo(403);
    assertThat(get("/v1/fx-conversions/" + id, readOnly).status()).isEqualTo(200);

    IssuedApiKey otherLedger =
        issueKeyForLedger(
            createLedger(token, "USD").ledgerId(), Scope.LEDGER_READ, Scope.LEDGER_POST);
    assertThat(get("/v1/fx-conversions/" + id, otherLedger.token()).status()).isEqualTo(404);
    assertThat(get("/v1/ledgers/" + usd.ledgerId() + "/fx-positions", otherLedger.token()).status())
        .isEqualTo(404);
    Response crossLedgerPost =
        call(
            HttpMethod.POST,
            path(),
            otherLedger.token(),
            Map.of("Idempotency-Key", UUID.randomUUID().toString()),
            body(usdWallet(), eurWallet, "1.00", "1"));
    assertThat(crossLedgerPost.status()).isEqualTo(404);
    assertThat(get("/v1/fx-conversions/" + UUID.randomUUID(), token).status()).isEqualTo(404);
    assertThat(get("/v1/fx-conversions/" + id, null).status()).isEqualTo(401);
  }

  @Test
  void domainErrorsMapToProblemDetails() {
    String gbpWallet = createAccount("WALLET_GBP", "LIABILITY", "CREDIT", "GBP", true, null);

    assertError(
        body(usdWallet(), usd.account("BANK_CASH").toString(), "1.00", "1"),
        422,
        "FX_SAME_CURRENCY");
    assertError(body(usdWallet(), gbpWallet, "1.00", "0.79"), 422, "FX_POSITION_ACCOUNT_MISSING");
    assertError(body(usdWallet(), eurWallet, "0.01", "0.4"), 422, "FX_AMOUNT_TOO_SMALL");
    assertError(body(usdWallet(), eurWallet, "1.00", "1e3"), 422, "FX_INVALID_RATE");
    assertError(body(usdWallet(), eurWallet, "1.00", "0"), 422, "FX_INVALID_RATE");
    assertError(body(usdWallet(), eurWallet, "1.00", "-1"), 422, "FX_INVALID_RATE");
    assertError(body(usdWallet(), eurWallet, "1.00", "1.0000000000001"), 422, "FX_INVALID_RATE");
    assertError(body(usdWallet(), eurWallet, "100.01", "1"), 422, "INSUFFICIENT_AVAILABLE_BALANCE");
    assertError(
        body(usdWallet(), eurWallet, "1.00", "1")
            .replace("\"currency\":\"USD\"", "\"currency\":\"EUR\""),
        422,
        "CURRENCY_MISMATCH");
    assertError(
        body(usdWallet(), UUID.randomUUID().toString(), "1.00", "1"), 422, "ACCOUNT_NOT_FOUND");
    assertError(body(usdWallet(), eurWallet, "1.001", "1"), 400, null);
    assertError(
        body(usdWallet(), eurWallet, "1.00", "1").replace("\"rate\":\"1\"", "\"rate\":1"),
        400,
        null);
    assertError(
        body(usdWallet(), eurWallet, "1.00", "1").replace("\"rateSource\":\"treasury-desk\",", ""),
        400,
        null);
    assertError(
        body(usdWallet(), eurWallet, "1.00", "1").replace("{", "{\"unknown\":1,"), 400, null);

    Response noKey = post(path(), token, body(usdWallet(), eurWallet, "1.00", "1"));
    assertThat(noKey.status()).isEqualTo(400);
    assertThat(balance(usdWallet().toString())).isEqualTo("100.00");
  }

  @Test
  void systemRoleRulesOnAccountCreation() {
    Response duplicate =
        post(
            "/v1/ledgers/" + usd.ledgerId() + "/accounts",
            token,
            accountBody("FX_POSITION_EUR_2", "ASSET", "DEBIT", "EUR", true, "FX_POSITION"));
    assertThat(duplicate.status()).isEqualTo(409);
    assertThat(duplicate.code()).isEqualTo("DUPLICATE_SYSTEM_ROLE");

    Response mustAllowNegative =
        post(
            "/v1/ledgers/" + usd.ledgerId() + "/accounts",
            token,
            accountBody("FX_POSITION_GBP", "ASSET", "DEBIT", "GBP", false, "FX_POSITION"));
    assertThat(mustAllowNegative.status()).isEqualTo(422);
    assertThat(mustAllowNegative.code()).isEqualTo("INVALID_SYSTEM_ROLE");

    Response unknownRole =
        post(
            "/v1/ledgers/" + usd.ledgerId() + "/accounts",
            token,
            accountBody("ODD", "ASSET", "DEBIT", "GBP", true, "TREASURY"));
    assertThat(unknownRole.status()).isEqualTo(400);

    JsonNode template = get("/v1/accounts/" + usd.account("FX_POSITION_USD"), token).json();
    assertThat(template.path("systemRole").asString()).isEqualTo("FX_POSITION");
    JsonNode wallet = get("/v1/accounts/" + eurWallet, token).json();
    assertThat(wallet.path("systemRole").isNull() || wallet.path("systemRole").isMissingNode())
        .isTrue();
  }

  @Test
  void reversingAConversionRestoresWalletsAndFxPositions() {
    Response created =
        convert(UUID.randomUUID().toString(), body(usdWallet(), eurWallet, "25.00", "1.0845"));
    String transactionId = created.json().path("transactionId").asString();

    Response reversed =
        call(
            HttpMethod.POST,
            "/v1/transactions/" + transactionId + "/reversal",
            token,
            Map.of("Idempotency-Key", UUID.randomUUID().toString()),
            null);

    assertThat(reversed.status()).as(reversed.text()).isEqualTo(201);
    assertThat(reversed.json().path("entries")).hasSize(4);
    assertThat(positions()).containsEntry("USD", "0.00").containsEntry("EUR", "0.00");
    assertThat(balance(usdWallet().toString())).isEqualTo("100.00");
    assertThat(balance(eurWallet)).isEqualTo("0.00");
    assertThat(get("/v1/fx-conversions/" + created.json().path("id").asString(), token).status())
        .isEqualTo(200);
  }

  private UUID usdWallet() {
    return usd.account("CUSTOMER_WALLETS");
  }

  private String path() {
    return "/v1/ledgers/" + usd.ledgerId() + "/fx-conversions";
  }

  private Response convert(String key, String body) {
    return call(HttpMethod.POST, path(), token, Map.of("Idempotency-Key", key), body);
  }

  private void assertError(String body, int status, String code) {
    Response response = convert(UUID.randomUUID().toString(), body);
    assertThat(response.status()).as(response.text()).isEqualTo(status);
    if (code != null) {
      assertThat(response.code()).isEqualTo(code);
    }
  }

  private static String body(Object source, Object target, String amount, String rate) {
    return """
    {"sourceAccountId":"%s","targetAccountId":"%s",\
    "sourceAmount":{"amount":"%s","currency":"USD"},"rate":"%s",\
    "rateSource":"treasury-desk","quoteReference":"quote-1","externalReference":"fx-1"}\
    """
        .formatted(source, target, amount, rate);
  }

  private String createAccount(
      String code,
      String type,
      String normal,
      String currency,
      boolean allowNegative,
      String role) {
    Response created =
        post(
            "/v1/ledgers/" + usd.ledgerId() + "/accounts",
            token,
            accountBody(code, type, normal, currency, allowNegative, role));
    assertThat(created.status()).as(created.text()).isEqualTo(201);
    return created.json().path("id").asString();
  }

  private static String accountBody(
      String code,
      String type,
      String normal,
      String currency,
      boolean allowNegative,
      String role) {
    return """
    {"code":"%s","name":"%s","type":"%s","normalBalance":"%s","currency":"%s",\
    "allowNegative":%s%s}\
    """
        .formatted(
            code,
            code,
            type,
            normal,
            currency,
            allowNegative,
            role == null ? "" : ",\"systemRole\":\"" + role + "\"");
  }

  private Map<String, String> positions() {
    Response response = get("/v1/ledgers/" + usd.ledgerId() + "/fx-positions", token);
    assertThat(response.status()).as(response.text()).isEqualTo(200);
    Map<String, String> result = new java.util.HashMap<>();
    for (JsonNode p : response.json().path("positions")) {
      result.put(p.path("currency").asString(), p.path("posted").path("amount").asString());
    }
    return result;
  }

  private String balance(String accountId) {
    return get("/v1/accounts/" + accountId + "/balance", token)
        .json()
        .path("posted")
        .path("amount")
        .asString();
  }
}
