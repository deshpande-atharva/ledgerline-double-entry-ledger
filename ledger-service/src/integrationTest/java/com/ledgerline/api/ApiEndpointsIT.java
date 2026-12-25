package com.ledgerline.api;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ApiIntegrationTest;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.stream.Collectors;
import java.util.stream.IntStream;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Nested;
import org.junit.jupiter.api.Test;
import org.springframework.http.MediaType;
import tools.jackson.databind.JsonNode;

class ApiEndpointsIT extends ApiIntegrationTest {

  private String token;
  private LedgerFixture usd;

  @BeforeEach
  void setUp() {
    token = allScopesKey();
    usd = createLedger(token, "USD");
  }

  private String cash() {
    return usd.account("BANK_CASH").toString();
  }

  private Response transfer(String debitCode, String creditCode, String amount) {
    return postTransaction(
        usd.ledgerId(),
        token,
        UUID.randomUUID().toString(),
        transfer(usd.account(debitCode), usd.account(creditCode), amount, "USD"));
  }

  @Nested
  class HappyPaths {

    @Test
    void createLedgerReturnsTheTemplateChartOfAccounts() {
      Response created =
          post("/v1/ledgers", token, "{\"name\":\"Payments EU\",\"currency\":\"EUR\"}");

      assertThat(created.status()).isEqualTo(201);
      JsonNode body = created.json();
      assertThat(body.path("defaultCurrency").asString()).isEqualTo("EUR");
      assertThat(body.path("accounts").size()).isEqualTo(10);
      assertThat(created.headers().getLocation())
          .hasPath("/v1/ledgers/" + body.path("id").asString() + "/accounts");
      List<String> codes = new ArrayList<>();
      body.path("accounts").forEach(a -> codes.add(a.path("code").asString()));
      assertThat(codes).contains("CUSTOMER_WALLETS", "FX_POSITION_EUR", "SUSPENSE");
    }

    @Test
    void accountsCanBeListedAndFetched() {
      Response list = get("/v1/ledgers/" + usd.ledgerId() + "/accounts", token);
      assertThat(list.status()).isEqualTo(200);
      assertThat(list.json().path("items").size()).isEqualTo(10);

      Response account = get("/v1/accounts/" + cash(), token);
      assertThat(account.status()).isEqualTo(200);
      assertThat(account.json().path("code").asString()).isEqualTo("BANK_CASH");
      assertThat(account.json().path("normalBalance").asString()).isEqualTo("DEBIT");
      assertThat(account.json().path("currency").asString()).isEqualTo("USD");
    }

    @Test
    void postedTransactionIsReadableAndUpdatesBalancesAndTrialBalance() {
      Instant before = Instant.now().minusSeconds(60);
      Response posted = transfer("BANK_CASH", "MERCHANT_PAYABLE", "12.34");

      assertThat(posted.status()).isEqualTo(201);
      assertThat(posted.headers().getFirst("Idempotent-Replayed")).isEqualTo("false");
      JsonNode body = posted.json();
      String transactionId = body.path("id").asString();
      assertThat(posted.headers().getLocation()).hasPath("/v1/transactions/" + transactionId);
      assertThat(body.path("status").asString()).isEqualTo("POSTED");
      assertThat(body.path("entries").size()).isEqualTo(2);
      assertThat(body.path("entries").get(0).path("amount").path("amount").asString())
          .isEqualTo("12.34");

      Response fetched = get("/v1/transactions/" + transactionId, token);
      assertThat(fetched.status()).isEqualTo(200);
      assertThat(fetched.json()).isEqualTo(body);

      JsonNode balance = get("/v1/accounts/" + cash() + "/balance", token).json();
      assertThat(balance.path("posted").path("amount").asString()).isEqualTo("12.34");
      assertThat(balance.path("available").path("amount").asString()).isEqualTo("12.34");
      assertThat(balance.path("pending").path("amount").asString()).isEqualTo("12.34");
      assertThat(balance.path("version").asLong()).isEqualTo(1);

      JsonNode atVersionZero =
          get("/v1/accounts/" + cash() + "/balance?asOfVersion=0", token).json();
      assertThat(atVersionZero.path("posted").path("amount").asString()).isEqualTo("0.00");
      assertThat(atVersionZero.path("asOfVersion").asLong()).isZero();

      JsonNode atEarlierTime =
          get("/v1/accounts/" + cash() + "/balance?asOfEffective=" + before, token).json();
      assertThat(atEarlierTime.path("posted").path("amount").asString()).isEqualTo("0.00");

      JsonNode trial = get("/v1/ledgers/" + usd.ledgerId() + "/trial-balance", token).json();
      assertThat(trial.path("balanced").asBoolean()).isTrue();
      assertThat(trial.path("currencies").get(0).path("currency").asString()).isEqualTo("USD");
      assertThat(
              trial
                  .path("currencies")
                  .get(0)
                  .path("postedDebitsMinusCredits")
                  .path("amount")
                  .asString())
          .isEqualTo("0.00");
    }

    @Test
    void externalReferenceAndMetadataAreStoredWithTheTransaction() {
      String body =
          """
          {"externalReference":"payout-2026-12-22-001","metadata":{"merchant":"m-42","batch":7},\
          "entries":[\
          {"accountId":"%s","direction":"DEBIT","amount":{"amount":"5.00","currency":"USD"}},\
          {"accountId":"%s","direction":"CREDIT","amount":{"amount":"5.00","currency":"USD"}}]}\
          """
              .formatted(usd.account("SETTLEMENT_CLEARING"), usd.account("PROCESSOR_RECEIVABLE"));
      Response posted = postTransaction(usd.ledgerId(), token, "ref-1", body);

      assertThat(posted.status()).isEqualTo(201);
      JsonNode fetched =
          get("/v1/transactions/" + posted.json().path("id").asString(), token).json();
      assertThat(fetched.path("externalReference").asString()).isEqualTo("payout-2026-12-22-001");
      assertThat(fetched.path("metadata").path("merchant").asString()).isEqualTo("m-42");
      assertThat(fetched.path("metadata").path("batch").asInt()).isEqualTo(7);
    }

    @Test
    void entriesArePagedByAccountVersion() {
      for (int i = 0; i < 5; i++) {
        assertThat(transfer("BANK_CASH", "MERCHANT_PAYABLE", "1.00").status()).isEqualTo(201);
      }
      Response first = get("/v1/accounts/" + cash() + "/entries?limit=2", token);
      assertThat(first.status()).isEqualTo(200);
      assertThat(versions(first.json())).containsExactly(1L, 2L);
      String cursor = first.json().path("nextCursor").asString();

      Response second = get("/v1/accounts/" + cash() + "/entries?limit=2&cursor=" + cursor, token);
      assertThat(versions(second.json())).containsExactly(3L, 4L);

      Response last =
          get(
              "/v1/accounts/"
                  + cash()
                  + "/entries?limit=2&cursor="
                  + second.json().path("nextCursor").asString(),
              token);
      assertThat(versions(last.json())).containsExactly(5L);
      assertThat(
              last.json().path("nextCursor").isNull()
                  || last.json().path("nextCursor").isMissingNode())
          .isTrue();
    }

    @Test
    void verificationRunCanBeRequestedAndFetched() {
      transfer("BANK_CASH", "MERCHANT_PAYABLE", "3.00");
      Response run = post("/v1/ledgers/" + usd.ledgerId() + "/verification-runs", token, null);

      assertThat(run.status()).isEqualTo(201);
      assertThat(run.json().path("status").asString()).isEqualTo("PASSED");
      assertThat(run.json().path("snapshotIsolation").asString())
          .isEqualTo("repeatable read, read only");
      assertThat(run.json().path("transactionsChecked").asLong()).isEqualTo(1);
      assertThat(run.json().path("entriesChecked").asLong()).isEqualTo(2);

      Response fetched = get("/v1/verification-runs/" + run.json().path("id").asString(), token);
      assertThat(fetched.status()).isEqualTo(200);
      assertThat(fetched.json()).isEqualTo(run.json());
    }
  }

  @Nested
  class Validation {

    private Response postBody(String body) {
      return postTransaction(usd.ledgerId(), token, UUID.randomUUID().toString(), body);
    }

    private String entries(String debitAmount, String creditAmount) {
      return """
      {"entries":[\
      {"accountId":"%s","direction":"DEBIT","amount":{"amount":%s,"currency":"USD"}},\
      {"accountId":"%s","direction":"CREDIT","amount":{"amount":%s,"currency":"USD"}}]}\
      """
          .formatted(
              usd.account("BANK_CASH"), debitAmount, usd.account("MERCHANT_PAYABLE"), creditAmount);
    }

    @Test
    void jsonNumberAmountIsRejected() {
      Response response = postBody(entries("12.34", "12.34"));

      assertThat(response.status()).isEqualTo(400);
      assertThat(response.code()).isEqualTo("MALFORMED_REQUEST");
      assertThat(response.headers().getContentType()).isEqualTo(MediaType.APPLICATION_PROBLEM_JSON);
    }

    @Test
    void integerJsonNumberAmountIsRejectedToo() {
      assertThat(postBody(entries("12", "12")).code()).isEqualTo("MALFORMED_REQUEST");
    }

    @Test
    void excessPrecisionIsRejectedRatherThanRounded() {
      Response response = postBody(entries("\"1.005\"", "\"1.005\""));

      assertThat(response.status()).isEqualTo(400);
      assertThat(response.code()).isEqualTo("INVALID_AMOUNT_FORMAT");
    }

    @Test
    void unknownPropertiesAreRejected() {
      String body =
          transfer(usd.account("BANK_CASH"), usd.account("MERCHANT_PAYABLE"), "1.00", "USD")
              .replace("{\"description\"", "{\"memo\":\"x\",\"description\"");
      Response response = postBody(body);

      assertThat(response.status()).isEqualTo(400);
      assertThat(response.code()).isEqualTo("MALFORMED_REQUEST");
    }

    @Test
    void duplicateJsonKeysAreRejected() {
      String body =
          transfer(usd.account("BANK_CASH"), usd.account("MERCHANT_PAYABLE"), "1.00", "USD")
              .replace(
                  "{\"description\":\"transfer\"", "{\"description\":\"a\",\"description\":\"b\"");
      assertThat(postBody(body).status()).isEqualTo(400);
    }

    @Test
    void malformedJsonIsRejected() {
      Response response = postBody("{\"entries\":[");

      assertThat(response.status()).isEqualTo(400);
      assertThat(response.code()).isEqualTo("MALFORMED_REQUEST");
    }

    @Test
    void moreThanOneHundredEntriesAreRejected() {
      String entry =
          "{\"accountId\":\"%s\",\"direction\":\"DEBIT\",\"amount\":{\"amount\":\"0.01\",\"currency\":\"USD\"}}"
              .formatted(usd.account("BANK_CASH"));
      String body =
          "{\"entries\":["
              + IntStream.range(0, 101).mapToObj(i -> entry).collect(Collectors.joining(","))
              + "]}";
      Response response = postBody(body);

      assertThat(response.status()).isEqualTo(400);
      assertThat(response.code()).isEqualTo("VALIDATION_FAILED");
      assertThat(response.json().path("errors").get(0).path("field").asString())
          .isEqualTo("entries");
    }

    @Test
    void overlongDescriptionAndOversizedMetadataAreRejected() {
      String longDescription =
          transfer(usd.account("BANK_CASH"), usd.account("MERCHANT_PAYABLE"), "1.00", "USD")
              .replace("\"transfer\"", "\"" + "d".repeat(501) + "\"");
      assertThat(postBody(longDescription).code()).isEqualTo("VALIDATION_FAILED");

      String bigMetadata =
          transfer(usd.account("BANK_CASH"), usd.account("MERCHANT_PAYABLE"), "1.00", "USD")
              .replace(
                  "{\"description\"",
                  "{\"metadata\":{\"blob\":\"" + "m".repeat(4100) + "\"},\"description\"");
      Response response = postBody(bigMetadata);
      assertThat(response.code()).isEqualTo("VALIDATION_FAILED");
      assertThat(response.json().path("errors").get(0).path("field").asString())
          .isEqualTo("metadata");
    }

    @Test
    void bodyConstraintViolationsOnAdminEndpointsCarryTheValidationCode() {
      Response response =
          post(
              "/v1/ledgers/" + usd.ledgerId() + "/accounts",
              token,
              """
              {"code":"bad code","name":"n","type":"ASSET","normalBalance":"DEBIT",\
              "currency":"USD","allowNegative":true}\
              """);

      assertThat(response.status()).isEqualTo(400);
      assertThat(response.code()).isEqualTo("VALIDATION_FAILED");
      assertThat(response.json().path("errors").get(0).path("field").asString()).isEqualTo("code");
    }

    @Test
    void bodiesOverTheSizeLimitAreRejected() {
      String huge = "{\"description\":\"" + "x".repeat(70_000) + "\",\"entries\":[]}";
      Response response = postBody(huge);

      assertThat(response.status()).isEqualTo(413);
      assertThat(response.code()).isEqualTo("REQUEST_TOO_LARGE");
    }

    @Test
    void idempotencyKeyIsRequiredAndValidated() {
      String body =
          transfer(usd.account("BANK_CASH"), usd.account("MERCHANT_PAYABLE"), "1.00", "USD");

      Response missing = postTransaction(usd.ledgerId(), token, null, body);
      assertThat(missing.status()).isEqualTo(400);
      assertThat(missing.code()).isEqualTo("IDEMPOTENCY_KEY_REQUIRED");

      Response tooLong = postTransaction(usd.ledgerId(), token, "k".repeat(256), body);
      assertThat(tooLong.code()).isEqualTo("INVALID_IDEMPOTENCY_KEY");

      Response withSpace = postTransaction(usd.ledgerId(), token, "has space", body);
      assertThat(withSpace.code()).isEqualTo("INVALID_IDEMPOTENCY_KEY");

      Response maxLength = postTransaction(usd.ledgerId(), token, "k".repeat(255), body);
      assertThat(maxLength.status()).isEqualTo(201);
    }

    @Test
    void balanceQueryRejectsBothHistoricalParameters() {
      Response response =
          get(
              "/v1/accounts/"
                  + cash()
                  + "/balance?asOfVersion=1&asOfEffective=2026-12-01T00:00:00Z",
              token);

      assertThat(response.status()).isEqualTo(400);
      assertThat(response.code()).isEqualTo("CONFLICTING_PARAMETERS");
    }

    @Test
    void pagingParametersAreValidated() {
      assertThat(get("/v1/accounts/" + cash() + "/entries?limit=501", token).code())
          .isEqualTo("INVALID_PARAMETER");
      assertThat(get("/v1/accounts/" + cash() + "/entries?limit=0", token).code())
          .isEqualTo("INVALID_PARAMETER");
      assertThat(get("/v1/accounts/" + cash() + "/entries?cursor=not-a-cursor", token).code())
          .isEqualTo("INVALID_CURSOR");
      String otherAccountCursor =
          AccountController.encodeCursor(usd.account("MERCHANT_PAYABLE"), 1);
      assertThat(
              get("/v1/accounts/" + cash() + "/entries?cursor=" + otherAccountCursor, token).code())
          .isEqualTo("INVALID_CURSOR");
    }

    @Test
    void malformedPathIdsAreRejected() {
      Response response = get("/v1/accounts/not-a-uuid", token);

      assertThat(response.status()).isEqualTo(400);
      assertThat(response.code()).isEqualTo("INVALID_PARAMETER");
    }
  }

  @Nested
  class DomainErrors {

    private Response postEntries(String... entries) {
      return postTransaction(
          usd.ledgerId(),
          token,
          UUID.randomUUID().toString(),
          "{\"entries\":[" + String.join(",", entries) + "]}");
    }

    private String entry(UUID account, String direction, String amount, String currency) {
      return "{\"accountId\":\"%s\",\"direction\":\"%s\",\"amount\":{\"amount\":\"%s\",\"currency\":\"%s\"}}"
          .formatted(account, direction, amount, currency);
    }

    private void assertRejected(Response response, int status, String code) {
      assertThat(response.status()).as(response.text()).isEqualTo(status);
      assertThat(response.code()).isEqualTo(code);
      assertThat(response.headers().getContentType()).isEqualTo(MediaType.APPLICATION_PROBLEM_JSON);
    }

    @Test
    void unbalanced() {
      assertRejected(
          postEntries(
              entry(usd.account("BANK_CASH"), "DEBIT", "10.00", "USD"),
              entry(usd.account("MERCHANT_PAYABLE"), "CREDIT", "9.99", "USD")),
          422,
          "UNBALANCED");
    }

    @Test
    void insufficientAvailableBalance() {
      assertRejected(
          postEntries(
              entry(usd.account("CUSTOMER_WALLETS"), "DEBIT", "1.00", "USD"),
              entry(usd.account("MERCHANT_PAYABLE"), "CREDIT", "1.00", "USD")),
          422,
          "INSUFFICIENT_AVAILABLE_BALANCE");
    }

    @Test
    void currencyMismatch() {
      assertRejected(
          postEntries(
              entry(usd.account("BANK_CASH"), "DEBIT", "1.00", "EUR"),
              entry(usd.account("MERCHANT_PAYABLE"), "CREDIT", "1.00", "EUR")),
          422,
          "CURRENCY_MISMATCH");
    }

    @Test
    void accountNotFound() {
      assertRejected(
          postEntries(
              entry(UUID.randomUUID(), "DEBIT", "1.00", "USD"),
              entry(usd.account("MERCHANT_PAYABLE"), "CREDIT", "1.00", "USD")),
          422,
          "ACCOUNT_NOT_FOUND");
    }

    @Test
    void ledgerMismatch() {
      LedgerFixture other = createLedger(token, "USD");
      assertRejected(
          postEntries(
              entry(other.account("BANK_CASH"), "DEBIT", "1.00", "USD"),
              entry(usd.account("MERCHANT_PAYABLE"), "CREDIT", "1.00", "USD")),
          422,
          "LEDGER_MISMATCH");
    }

    @Test
    void invalidAmount() {
      assertRejected(
          postEntries(
              entry(usd.account("BANK_CASH"), "DEBIT", "0.00", "USD"),
              entry(usd.account("MERCHANT_PAYABLE"), "CREDIT", "0.00", "USD")),
          422,
          "INVALID_AMOUNT");
    }

    @Test
    void tooFewEntries() {
      assertRejected(
          postEntries(entry(usd.account("BANK_CASH"), "DEBIT", "1.00", "USD")),
          422,
          "TOO_FEW_ENTRIES");
    }

    @Test
    void unsupportedCurrency() {
      assertRejected(
          postEntries(
              entry(usd.account("BANK_CASH"), "DEBIT", "1.00", "XTS"),
              entry(usd.account("MERCHANT_PAYABLE"), "CREDIT", "1.00", "XTS")),
          422,
          "UNSUPPORTED_CURRENCY");
    }

    @Test
    void amountOverflow() {
      String max = "92233720368547758.07";
      assertRejected(
          postEntries(
              entry(usd.account("BANK_CASH"), "DEBIT", max, "USD"),
              entry(usd.account("BANK_CASH"), "DEBIT", max, "USD"),
              entry(usd.account("MERCHANT_PAYABLE"), "CREDIT", max, "USD"),
              entry(usd.account("MERCHANT_PAYABLE"), "CREDIT", max, "USD")),
          422,
          "AMOUNT_OVERFLOW");
    }

    @Test
    void unknownLedgerIsNotFound() {
      Response response =
          postTransaction(
              UUID.randomUUID(),
              token,
              "k",
              transfer(usd.account("BANK_CASH"), usd.account("MERCHANT_PAYABLE"), "1.00", "USD"));

      assertRejected(response, 404, "LEDGER_NOT_FOUND");
      assertRejected(
          get("/v1/ledgers/" + UUID.randomUUID() + "/accounts", token), 404, "LEDGER_NOT_FOUND");
      assertRejected(get("/v1/accounts/" + UUID.randomUUID(), token), 404, "NOT_FOUND");
      assertRejected(get("/v1/transactions/" + UUID.randomUUID(), token), 404, "NOT_FOUND");
    }
  }

  @Test
  void keysetPaginationIsStableWhilePostingsContinue() throws Exception {
    for (int i = 0; i < 20; i++) {
      transfer("BANK_CASH", "MERCHANT_PAYABLE", "1.00");
    }
    AtomicBoolean stop = new AtomicBoolean();
    AtomicInteger posted = new AtomicInteger(20);
    ExecutorService writers = Executors.newFixedThreadPool(4);
    List<Future<?>> futures = new ArrayList<>();
    for (int w = 0; w < 4; w++) {
      futures.add(
          writers.submit(() -> {
            while (!stop.get()) {
              if (transfer("BANK_CASH", "MERCHANT_PAYABLE", "1.00").status() == 201) {
                posted.incrementAndGet();
              }
            }
          }));
    }
    List<Long> seen = new ArrayList<>();
    try {
      String cursor = null;
      int pages = 0;
      do {
        String path =
            "/v1/accounts/"
                + cash()
                + "/entries?limit=7"
                + (cursor == null ? "" : "&cursor=" + cursor);
        JsonNode page = get(path, token).json();
        seen.addAll(versions(page));
        JsonNode next = page.path("nextCursor");
        cursor = next.isMissingNode() || next.isNull() ? null : next.asString();
        pages++;
      } while (cursor != null && pages < 40);
    } finally {
      stop.set(true);
      for (Future<?> f : futures) {
        f.get(1, TimeUnit.MINUTES);
      }
      writers.shutdown();
    }

    assertThat(seen).doesNotHaveDuplicates().isSorted();
    assertThat(seen.getFirst()).isEqualTo(1L);
    assertThat(seen.getLast()).isEqualTo((long) seen.size());
    assertThat(seen.size()).isGreaterThanOrEqualTo(20);
    long finalCount =
        get("/v1/accounts/" + cash() + "/balance", token).json().path("version").asLong();
    assertThat(finalCount).isEqualTo(posted.get());
  }

  private static List<Long> versions(JsonNode page) {
    List<Long> versions = new ArrayList<>();
    page.path("items").forEach(e -> versions.add(e.path("accountVersion").asLong()));
    return versions;
  }
}
