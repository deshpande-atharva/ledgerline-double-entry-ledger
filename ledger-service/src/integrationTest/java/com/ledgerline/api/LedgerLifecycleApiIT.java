package com.ledgerline.api;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ApiIntegrationTest;
import com.ledgerline.security.IssuedApiKey;
import com.ledgerline.security.Scope;
import java.time.Instant;
import java.time.YearMonth;
import java.time.ZoneOffset;
import java.time.temporal.ChronoUnit;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Nested;
import org.junit.jupiter.api.Test;
import org.springframework.http.HttpMethod;
import tools.jackson.databind.JsonNode;

class LedgerLifecycleApiIT extends ApiIntegrationTest {

  private String token;
  private LedgerFixture usd;

  @BeforeEach
  void setUp() {
    token = allScopesKey();
    usd = createLedger(token, "USD");
    Response funded =
        postTransaction(
            usd.ledgerId(),
            token,
            UUID.randomUUID().toString(),
            transfer(usd.account("BANK_CASH"), wallet(), "10.00", "USD"));
    assertThat(funded.status()).as(funded.text()).isEqualTo(201);
  }

  private UUID wallet() {
    return usd.account("CUSTOMER_WALLETS");
  }

  private UUID merchant() {
    return usd.account("MERCHANT_PAYABLE");
  }

  private Response idempotent(String path, String key, String body) {
    return idempotent(path, token, key, body);
  }

  private Response idempotent(String path, String apiToken, String key, String body) {
    return call(HttpMethod.POST, path, apiToken, Map.of("Idempotency-Key", key), body);
  }

  private String holdBody(String amount) {
    return """
    {"sourceAccountId":"%s","destinationAccountId":"%s",\
    "amount":{"amount":"%s","currency":"USD"},"expiresAt":"%s","externalReference":"auth-1"}\
    """
        .formatted(wallet(), merchant(), amount, Instant.now().plus(1, ChronoUnit.HOURS));
  }

  private Response authorize(String amount) {
    return idempotent(
        "/v1/ledgers/" + usd.ledgerId() + "/holds", UUID.randomUUID().toString(), holdBody(amount));
  }

  private String holdId(Response response) {
    return response.json().path("id").asString();
  }

  private String availableWallet() {
    return get("/v1/accounts/" + wallet() + "/balance", token)
        .json()
        .path("available")
        .path("amount")
        .asString();
  }

  @Nested
  class Accounts {

    @Test
    void accountIsCreatedWithItsBalanceRowAndDuplicateCodesConflict() {
      String body =
          """
          {"code":"WALLET_ALICE","name":"Alice wallet","type":"LIABILITY",\
          "normalBalance":"CREDIT","currency":"USD","allowNegative":false}\
          """;

      Response created = post("/v1/ledgers/" + usd.ledgerId() + "/accounts", token, body);

      assertThat(created.status()).as(created.text()).isEqualTo(201);
      String id = created.json().path("id").asString();
      assertThat(created.headers().getLocation()).hasPath("/v1/accounts/" + id);
      assertThat(created.json().path("allowNegative").asBoolean()).isFalse();
      Response balance = get("/v1/accounts/" + id + "/balance", token);
      assertThat(balance.status()).isEqualTo(200);
      assertThat(balance.json().path("version").asLong()).isZero();

      Response duplicate = post("/v1/ledgers/" + usd.ledgerId() + "/accounts", token, body);
      assertThat(duplicate.status()).isEqualTo(409);
      assertThat(duplicate.code()).isEqualTo("DUPLICATE_ACCOUNT_CODE");
    }

    @Test
    void accountCreationValidatesInputAndRequiresAdmin() {
      Response invalid =
          post(
              "/v1/ledgers/" + usd.ledgerId() + "/accounts",
              token,
              """
              {"code":"lower","name":"x","type":"ASSET","normalBalance":"DEBIT",\
              "currency":"USD","allowNegative":true}\
              """);
      assertThat(invalid.status()).isEqualTo(400);

      Response unsupported =
          post(
              "/v1/ledgers/" + usd.ledgerId() + "/accounts",
              token,
              """
              {"code":"XYZ_CASH","name":"x","type":"ASSET","normalBalance":"DEBIT",\
              "currency":"XYZ","allowNegative":true}\
              """);
      assertThat(unsupported.status()).isEqualTo(422);
      assertThat(unsupported.code()).isEqualTo("UNSUPPORTED_CURRENCY");

      Response forbidden =
          post(
              "/v1/ledgers/" + usd.ledgerId() + "/accounts",
              issueKey(Scope.LEDGER_POST, Scope.LEDGER_READ),
              """
              {"code":"OTHER","name":"x","type":"ASSET","normalBalance":"DEBIT",\
              "currency":"USD","allowNegative":true}\
              """);
      assertThat(forbidden.status()).isEqualTo(403);
    }
  }

  @Nested
  class Holds {

    @Test
    void authorizeCaptureAndReadAHold() {
      Response authorized = authorize("4.00");

      assertThat(authorized.status()).as(authorized.text()).isEqualTo(201);
      String id = holdId(authorized);
      assertThat(authorized.headers().getLocation()).hasPath("/v1/holds/" + id);
      assertThat(authorized.json().path("state").asString()).isEqualTo("AUTHORIZED");
      assertThat(availableWallet()).isEqualTo("6.00");

      Response captured =
          idempotent(
              "/v1/holds/" + id + "/capture",
              UUID.randomUUID().toString(),
              "{\"amount\":{\"amount\":\"2.50\",\"currency\":\"USD\"}}");

      assertThat(captured.status()).as(captured.text()).isEqualTo(200);
      assertThat(captured.json().path("state").asString()).isEqualTo("CAPTURED");
      assertThat(captured.json().path("capturedAmount").path("amount").asString())
          .isEqualTo("2.50");
      assertThat(availableWallet()).isEqualTo("7.50");
      String captureTransaction = captured.json().path("captureTransactionId").asString();
      Response capture = get("/v1/transactions/" + captureTransaction, token);
      assertThat(capture.json().path("kind").asString()).isEqualTo("HOLD_CAPTURE");
      Response authorization =
          get(
              "/v1/transactions/" + captured.json().path("authorizationTransactionId").asString(),
              token);
      assertThat(authorization.json().path("status").asString()).isEqualTo("ARCHIVED");

      Response fetched = get("/v1/holds/" + id, token);
      assertThat(fetched.status()).isEqualTo(200);
      assertThat(fetched.json().path("state").asString()).isEqualTo("CAPTURED");

      Response again =
          idempotent(
              "/v1/holds/" + id + "/capture",
              UUID.randomUUID().toString(),
              "{\"amount\":{\"amount\":\"1.00\",\"currency\":\"USD\"}}");
      assertThat(again.status()).isEqualTo(409);
      assertThat(again.code()).isEqualTo("HOLD_NOT_AUTHORIZED");
    }

    @Test
    void idempotencyKeysOfEveryHoldOperationVerifyClean() {
      String released = holdId(authorize("1.00"));
      String captured = holdId(authorize("2.00"));
      assertThat(
              idempotent("/v1/holds/" + released + "/release", UUID.randomUUID().toString(), null)
                  .status())
          .isEqualTo(200);
      assertThat(
              idempotent(
                      "/v1/holds/" + captured + "/capture",
                      UUID.randomUUID().toString(),
                      "{\"amount\":{\"amount\":\"1.50\",\"currency\":\"USD\"}}")
                  .status())
          .isEqualTo(200);

      Response run = post("/v1/ledgers/" + usd.ledgerId() + "/verification-runs", token, null);

      assertThat(run.status()).isEqualTo(201);
      assertThat(run.json().path("violations")).as(run.text()).isEmpty();
      assertThat(run.json().path("status").asString()).isEqualTo("PASSED");
    }

    @Test
    void releaseWithAndWithoutABody() {
      String first = holdId(authorize("1.00"));
      String second = holdId(authorize("1.00"));

      Response released =
          idempotent("/v1/holds/" + first + "/release", UUID.randomUUID().toString(), null);
      Response releasedWithBody =
          idempotent("/v1/holds/" + second + "/release", UUID.randomUUID().toString(), "{}");

      assertThat(released.status()).as(released.text()).isEqualTo(200);
      assertThat(released.json().path("state").asString()).isEqualTo("RELEASED");
      assertThat(releasedWithBody.status()).as(releasedWithBody.text()).isEqualTo(200);
      assertThat(availableWallet()).isEqualTo("10.00");
    }

    @Test
    void holdErrorsMapToProblemDetails() {
      Response overdraw = authorize("10.01");
      assertThat(overdraw.status()).isEqualTo(422);
      assertThat(overdraw.code()).isEqualTo("INSUFFICIENT_AVAILABLE_BALANCE");

      String id = holdId(authorize("1.00"));
      Response tooMuch =
          idempotent(
              "/v1/holds/" + id + "/capture",
              UUID.randomUUID().toString(),
              "{\"amount\":{\"amount\":\"1.01\",\"currency\":\"USD\"}}");
      assertThat(tooMuch.status()).isEqualTo(422);
      assertThat(tooMuch.code()).isEqualTo("CAPTURE_EXCEEDS_AUTHORIZED");

      Response pastExpiry =
          idempotent(
              "/v1/ledgers/" + usd.ledgerId() + "/holds",
              UUID.randomUUID().toString(),
              holdBody("1.00")
                  .replaceAll(
                      "\"expiresAt\":\"[^\"]+\"", "\"expiresAt\":\"2020-01-01T00:00:00Z\""));
      assertThat(pastExpiry.status()).isEqualTo(422);
      assertThat(pastExpiry.code()).isEqualTo("INVALID_HOLD_EXPIRY");

      Response missing = get("/v1/holds/" + UUID.randomUUID(), token);
      assertThat(missing.status()).isEqualTo(404);

      Response noKey = post("/v1/holds/" + id + "/release", token, null);
      assertThat(noKey.status()).isEqualTo(400);
    }

    @Test
    void replayReturnsTheSameStatusBodyAndLocation() {
      String key = UUID.randomUUID().toString();
      String body = holdBody("2.00");
      String path = "/v1/ledgers/" + usd.ledgerId() + "/holds";

      Response first = idempotent(path, key, body);
      Response replay = idempotent(path, key, body);

      assertThat(replay.status()).isEqualTo(first.status());
      assertThat(replay.body()).isEqualTo(first.body());
      assertThat(replay.headers().getLocation()).isEqualTo(first.headers().getLocation());
      assertThat(replay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
      assertThat(first.headers().getFirst("Idempotent-Replayed")).isEqualTo("false");
      assertThat(availableWallet()).isEqualTo("8.00");

      String id = holdId(first);
      String releaseKey = UUID.randomUUID().toString();
      Response released = idempotent("/v1/holds/" + id + "/release", releaseKey, null);
      Response releaseReplay = idempotent("/v1/holds/" + id + "/release", releaseKey, null);
      assertThat(releaseReplay.status()).isEqualTo(200);
      assertThat(releaseReplay.body()).isEqualTo(released.body());
      assertThat(releaseReplay.headers().getLocation()).isEqualTo(released.headers().getLocation());
      assertThat(releaseReplay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    }

    @Test
    void keyReusedForAnotherOperationIsRejected() {
      String key = UUID.randomUUID().toString();
      String id =
          holdId(idempotent("/v1/ledgers/" + usd.ledgerId() + "/holds", key, holdBody("1.00")));

      Response reused = idempotent("/v1/holds/" + id + "/release", key, null);

      assertThat(reused.status()).isEqualTo(422);
      assertThat(reused.code()).isEqualTo("IDEMPOTENCY_KEY_REUSED");
      assertThat(get("/v1/holds/" + id, token).json().path("state").asString())
          .isEqualTo("AUTHORIZED");
    }

    @Test
    void scopesAndLedgerRestrictionApply() {
      String id = holdId(authorize("1.00"));
      LedgerFixture other = createLedger(token, "USD");
      IssuedApiKey otherLedgerKey =
          issueKeyForLedger(other.ledgerId(), Scope.LEDGER_READ, Scope.LEDGER_POST);
      String readOnly = issueKey(Scope.LEDGER_READ);

      assertThat(get("/v1/holds/" + id, otherLedgerKey.token()).status()).isEqualTo(404);
      assertThat(
              idempotent(
                      "/v1/holds/" + id + "/release",
                      otherLedgerKey.token(),
                      UUID.randomUUID().toString(),
                      null)
                  .status())
          .isEqualTo(404);
      assertThat(
              idempotent(
                      "/v1/ledgers/" + usd.ledgerId() + "/holds",
                      otherLedgerKey.token(),
                      UUID.randomUUID().toString(),
                      holdBody("1.00"))
                  .status())
          .isEqualTo(404);
      assertThat(
              idempotent(
                      "/v1/holds/" + id + "/release", readOnly, UUID.randomUUID().toString(), null)
                  .status())
          .isEqualTo(403);
      assertThat(get("/v1/holds/" + id, readOnly).status()).isEqualTo(200);
      assertThat(get("/v1/holds/" + id, null).status()).isEqualTo(401);
    }
  }

  @Nested
  class Reversals {

    private String postedTransaction() {
      Response posted =
          postTransaction(
              usd.ledgerId(),
              token,
              UUID.randomUUID().toString(),
              transfer(wallet(), merchant(), "3.00", "USD"));
      assertThat(posted.status()).isEqualTo(201);
      return posted.json().path("id").asString();
    }

    @Test
    void reversalIsCreatedOnceAndReplayed() {
      String target = postedTransaction();
      String key = UUID.randomUUID().toString();

      Response reversed = idempotent("/v1/transactions/" + target + "/reversal", key, null);
      Response replay = idempotent("/v1/transactions/" + target + "/reversal", key, null);

      assertThat(reversed.status()).as(reversed.text()).isEqualTo(201);
      JsonNode body = reversed.json();
      assertThat(body.path("kind").asString()).isEqualTo("REVERSAL");
      assertThat(body.path("reversesTransactionId").asString()).isEqualTo(target);
      assertThat(reversed.headers().getLocation())
          .hasPath("/v1/transactions/" + body.path("id").asString());
      assertThat(replay.body()).isEqualTo(reversed.body());
      assertThat(replay.headers().getLocation()).isEqualTo(reversed.headers().getLocation());
      assertThat(availableWallet()).isEqualTo("10.00");

      Response second =
          idempotent(
              "/v1/transactions/" + target + "/reversal",
              UUID.randomUUID().toString(),
              "{\"description\":\"again\"}");
      assertThat(second.status()).isEqualTo(409);
      assertThat(second.code()).isEqualTo("TRANSACTION_ALREADY_REVERSED");

      Response ofReversal =
          idempotent(
              "/v1/transactions/" + body.path("id").asString() + "/reversal",
              UUID.randomUUID().toString(),
              null);
      assertThat(ofReversal.status()).isEqualTo(422);
      assertThat(ofReversal.code()).isEqualTo("TRANSACTION_NOT_REVERSIBLE");
    }

    @Test
    void reversalValidatesItsEffectiveTimeAndTarget() {
      String target = postedTransaction();

      Response early =
          idempotent(
              "/v1/transactions/" + target + "/reversal",
              UUID.randomUUID().toString(),
              "{\"effectiveAt\":\"2020-01-01T00:00:00Z\"}");
      assertThat(early.status()).isEqualTo(422);
      assertThat(early.code()).isEqualTo("REVERSAL_EFFECTIVE_BEFORE_TARGET");

      Response missing =
          idempotent(
              "/v1/transactions/" + UUID.randomUUID() + "/reversal",
              UUID.randomUUID().toString(),
              null);
      assertThat(missing.status()).isEqualTo(404);
    }

    @Test
    void adjustmentsWithinTheThresholdArePostedWithAReasonAndOtherKindsAreRefused()
        throws Exception {
      String target = postedTransaction();
      String adjustment =
          """
          {"kind":"ADJUSTMENT","reason":"bank fee correction","adjustsTransactionId":"%s",\
          "entries":[\
          {"accountId":"%s","direction":"DEBIT","amount":{"amount":"0.10","currency":"USD"}},\
          {"accountId":"%s","direction":"CREDIT","amount":{"amount":"0.10","currency":"USD"}}]}\
          """
              .formatted(target, usd.account("WRITE_OFF_EXPENSE"), usd.account("SUSPENSE"));

      Response unapproved =
          postTransaction(usd.ledgerId(), token, UUID.randomUUID().toString(), adjustment);
      assertThat(unapproved.status()).as(unapproved.text()).isEqualTo(422);
      assertThat(unapproved.code()).isEqualTo("ADJUSTMENT_REQUIRES_APPROVAL");

      setAdjustmentThreshold(usd.ledgerId(), "USD", 10);
      Response posted =
          postTransaction(usd.ledgerId(), token, UUID.randomUUID().toString(), adjustment);
      assertThat(posted.status()).as(posted.text()).isEqualTo(201);
      assertThat(posted.json().path("kind").asString()).isEqualTo("ADJUSTMENT");
      assertThat(posted.json().path("reason").asString()).isEqualTo("bank fee correction");
      assertThat(posted.json().path("adjustsTransactionId").asString()).isEqualTo(target);

      Response noReason =
          postTransaction(
              usd.ledgerId(),
              token,
              UUID.randomUUID().toString(),
              adjustment.replace("\"reason\":\"bank fee correction\",", ""));
      assertThat(noReason.status()).isEqualTo(422);
      assertThat(noReason.code()).isEqualTo("ADJUSTMENT_REASON_REQUIRED");

      Response reversalKind =
          postTransaction(
              usd.ledgerId(),
              token,
              UUID.randomUUID().toString(),
              adjustment.replace("\"ADJUSTMENT\"", "\"REVERSAL\""));
      assertThat(reversalKind.status()).isEqualTo(422);
      assertThat(reversalKind.code()).isEqualTo("TRANSACTION_KIND_NOT_ALLOWED");
    }
  }

  @Nested
  class Periods {

    @Test
    void periodsAreListedOpenedReadAndClosed() {
      Response listed = get("/v1/ledgers/" + usd.ledgerId() + "/periods", token);
      assertThat(listed.status()).isEqualTo(200);
      assertThat(listed.json().path("periods").size()).isEqualTo(2);

      Response opened =
          post(
              "/v1/ledgers/" + usd.ledgerId() + "/periods",
              token,
              "{\"startsAt\":\"2021-01-01T00:00:00Z\",\"endsAt\":\"2021-02-01T00:00:00Z\"}");
      assertThat(opened.status()).as(opened.text()).isEqualTo(201);
      String id = opened.json().path("id").asString();
      assertThat(opened.headers().getLocation()).hasPath("/v1/periods/" + id);

      Response closed = post("/v1/periods/" + id + "/close", token, null);
      assertThat(closed.status()).as(closed.text()).isEqualTo(200);
      assertThat(closed.json().path("status").asString()).isEqualTo("CLOSED");
      assertThat(closed.json().path("closingBalances").size()).isEqualTo(12);

      Response fetched = get("/v1/periods/" + id, token);
      assertThat(fetched.json().path("closingBalances").size()).isEqualTo(12);
      assertThat(fetched.json().path("closedBy").isNull()).isFalse();

      Response again = post("/v1/periods/" + id + "/close", token, null);
      assertThat(again.status()).isEqualTo(409);
      assertThat(again.code()).isEqualTo("PERIOD_ALREADY_CLOSED");

      Response intoClosed =
          postTransaction(
              usd.ledgerId(),
              token,
              UUID.randomUUID().toString(),
              transfer(usd.account("BANK_CASH"), wallet(), "1.00", "USD")
                  .replace(
                      "{\"description\"",
                      "{\"effectiveAt\":\"2021-01-15T00:00:00Z\",\"description\""));
      assertThat(intoClosed.status()).isEqualTo(422);
      assertThat(intoClosed.code()).isEqualTo("PERIOD_CLOSED");
    }

    @Test
    void periodErrorsMapToProblemDetails() {
      YearMonth current = YearMonth.now(ZoneOffset.UTC);
      Response overlap =
          post(
              "/v1/ledgers/" + usd.ledgerId() + "/periods",
              token,
              "{\"startsAt\":\"%s\",\"endsAt\":\"%s\"}"
                  .formatted(
                      current.atDay(2).atStartOfDay(ZoneOffset.UTC).toInstant(),
                      current.plusMonths(4).atDay(1).atStartOfDay(ZoneOffset.UTC).toInstant()));
      assertThat(overlap.status()).isEqualTo(409);
      assertThat(overlap.code()).isEqualTo("PERIOD_OVERLAP");

      String currentId =
          get("/v1/ledgers/" + usd.ledgerId() + "/periods", token)
              .json()
              .path("periods")
              .get(0)
              .path("id")
              .asString();
      Response notEnded = post("/v1/periods/" + currentId + "/close", token, null);
      assertThat(notEnded.status()).isEqualTo(409);
      assertThat(notEnded.code()).isEqualTo("PERIOD_NOT_ENDED");

      Response noPeriod =
          postTransaction(
              usd.ledgerId(),
              token,
              UUID.randomUUID().toString(),
              transfer(usd.account("BANK_CASH"), wallet(), "1.00", "USD")
                  .replace(
                      "{\"description\"",
                      "{\"effectiveAt\":\"2019-01-15T00:00:00Z\",\"description\""));
      assertThat(noPeriod.status()).isEqualTo(422);
      assertThat(noPeriod.code()).isEqualTo("PERIOD_NOT_FOUND");

      Response invalid =
          post(
              "/v1/ledgers/" + usd.ledgerId() + "/periods",
              token,
              "{\"startsAt\":\"2021-02-01T00:00:00Z\",\"endsAt\":\"2021-01-01T00:00:00Z\"}");
      assertThat(invalid.status()).isEqualTo(422);
      assertThat(invalid.code()).isEqualTo("INVALID_PERIOD");
    }

    @Test
    void periodAdministrationRequiresAdminAndRespectsLedgerScope() {
      String postOnly = issueKey(Scope.LEDGER_POST, Scope.LEDGER_READ);
      LedgerFixture other = createLedger(token, "USD");
      IssuedApiKey otherAdmin =
          issueKeyForLedger(other.ledgerId(), Scope.LEDGER_ADMIN, Scope.LEDGER_READ);
      String periodId =
          get("/v1/ledgers/" + usd.ledgerId() + "/periods", token)
              .json()
              .path("periods")
              .get(0)
              .path("id")
              .asString();

      assertThat(post("/v1/periods/" + periodId + "/close", postOnly, null).status())
          .isEqualTo(403);
      assertThat(get("/v1/periods/" + periodId, otherAdmin.token()).status()).isEqualTo(404);
      assertThat(post("/v1/periods/" + periodId + "/close", otherAdmin.token(), null).status())
          .isEqualTo(404);
      assertThat(get("/v1/ledgers/" + usd.ledgerId() + "/periods", otherAdmin.token()).status())
          .isEqualTo(404);
    }
  }
}
