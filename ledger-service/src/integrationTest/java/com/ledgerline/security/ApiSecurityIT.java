package com.ledgerline.security;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ApiIntegrationTest;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Nested;
import org.junit.jupiter.api.Test;
import org.springframework.http.HttpHeaders;
import org.springframework.http.HttpMethod;

/** Authentication, scopes, ledger restriction and attribution over real HTTP. */
class ApiSecurityIT extends ApiIntegrationTest {

  private String admin;
  private LedgerFixture ledger;

  @BeforeEach
  void setUp() {
    admin = allScopesKey();
    ledger = createLedger(admin, "USD");
  }

  private String accountsPath(UUID ledgerId) {
    return "/v1/ledgers/" + ledgerId + "/accounts";
  }

  private Response withAuthorization(String headerValue) {
    return call(
        HttpMethod.GET,
        accountsPath(ledger.ledgerId()),
        null,
        Map.of(HttpHeaders.AUTHORIZATION, headerValue),
        null);
  }

  @Nested
  class Authentication {

    @Test
    void missingTokenIsUnauthenticated() {
      Response response = get(accountsPath(ledger.ledgerId()), null);

      assertThat(response.status()).isEqualTo(401);
      assertThat(response.code()).isEqualTo("UNAUTHENTICATED");
      assertThat(response.headers().getContentType()).hasToString("application/problem+json");
      assertThat(response.headers().getFirst(HttpHeaders.WWW_AUTHENTICATE)).startsWith("Bearer");
    }

    @Test
    void malformedTokensAreRejected() {
      String valid = issueKey(Scope.LEDGER_READ);
      List<String> malformed =
          List.of(
              "Bearer not-a-token",
              "Bearer ",
              "Bearer " + valid + "x",
              "Bearer " + valid.replace("ll_", "LL_"),
              "Basic " + valid,
              valid);

      for (String header : malformed) {
        Response response = withAuthorization(header);
        assertThat(response.status()).as(header).isEqualTo(401);
        assertThat(response.code()).as(header).isEqualTo("INVALID_API_KEY");
      }
    }

    @Test
    void wellFormedTokensWithUnknownIdOrWrongSecretAreRejected() {
      String valid = issueKey(Scope.LEDGER_READ);
      String unknownId =
          "ll_" + UUID.randomUUID().toString().replace("-", "") + valid.substring(35);
      char last = valid.charAt(valid.length() - 1);
      String wrongSecret = valid.substring(0, valid.length() - 1) + (last == 'A' ? 'B' : 'A');

      assertThat(withAuthorization("Bearer " + valid).status()).isEqualTo(200);
      assertThat(withAuthorization("Bearer " + unknownId).status()).isEqualTo(401);
      assertThat(withAuthorization("Bearer " + wrongSecret).status()).isEqualTo(401);
    }

    @Test
    void revokedKeyIsRejected() throws Exception {
      IssuedApiKey key = apiKeys.issue("to-revoke", java.util.EnumSet.of(Scope.LEDGER_READ), null);
      assertThat(get(accountsPath(ledger.ledgerId()), key.token()).status()).isEqualTo(200);

      try (Connection owner = connectAsOwner();
          PreparedStatement revoke =
              owner.prepareStatement(
                  "UPDATE ledger.api_keys SET revoked_at = now() WHERE id = ?")) {
        revoke.setObject(1, key.keyId());
        assertThat(revoke.executeUpdate()).isEqualTo(1);
      }

      Response response = get(accountsPath(ledger.ledgerId()), key.token());
      assertThat(response.status()).isEqualTo(401);
      assertThat(response.code()).isEqualTo("INVALID_API_KEY");
    }

    @Test
    void unknownPathsStillRequireAuthentication() {
      assertThat(get("/v1/nothing-here", null).status()).isEqualTo(401);
      assertThat(get("/actuator/env", null).status()).isEqualTo(401);
      assertThat(get("/v3/api-docs", null).status()).isEqualTo(401);
    }
  }

  @Nested
  class Scopes {

    @Test
    void readKeyCannotPostOrAdminister() {
      String read = issueKey(Scope.LEDGER_READ);
      String body =
          transfer(ledger.account("BANK_CASH"), ledger.account("MERCHANT_PAYABLE"), "1.00", "USD");

      Response posting = postTransaction(ledger.ledgerId(), read, "k-1", body);
      Response creating = post("/v1/ledgers", read, "{\"name\":\"x\",\"currency\":\"USD\"}");
      Response verifying =
          post("/v1/ledgers/" + ledger.ledgerId() + "/verification-runs", read, null);

      for (Response response : List.of(posting, creating, verifying)) {
        assertThat(response.status()).isEqualTo(403);
        assertThat(response.code()).isEqualTo("INSUFFICIENT_SCOPE");
      }
    }

    @Test
    void postKeyCannotRead() {
      String postOnly = issueKey(Scope.LEDGER_POST);

      Response response = get(accountsPath(ledger.ledgerId()), postOnly);

      assertThat(response.status()).isEqualTo(403);
      assertThat(response.code()).isEqualTo("INSUFFICIENT_SCOPE");
    }

    @Test
    void verificationRunsRequireAdmin() {
      Response run = post("/v1/ledgers/" + ledger.ledgerId() + "/verification-runs", admin, null);
      String runPath = "/v1/verification-runs/" + run.json().path("id").asString();

      assertThat(get(runPath, issueKey(Scope.LEDGER_READ, Scope.LEDGER_POST)).status())
          .isEqualTo(403);
      assertThat(get(runPath, issueKey(Scope.LEDGER_ADMIN)).status()).isEqualTo(200);
    }
  }

  @Nested
  class LedgerRestriction {

    private LedgerFixture other;
    private String restricted;
    private UUID otherTransaction;
    private String otherRunPath;

    @BeforeEach
    void setUp() {
      other = createLedger(admin, "USD");
      restricted =
          issueKeyForLedger(
                  ledger.ledgerId(), Scope.LEDGER_READ, Scope.LEDGER_POST, Scope.LEDGER_ADMIN)
              .token();
      Response posted =
          postTransaction(
              other.ledgerId(),
              admin,
              "other-" + UUID.randomUUID(),
              transfer(
                  other.account("BANK_CASH"), other.account("MERCHANT_PAYABLE"), "1.00", "USD"));
      otherTransaction = UUID.fromString(posted.json().path("id").asString());
      Response run = post("/v1/ledgers/" + other.ledgerId() + "/verification-runs", admin, null);
      otherRunPath = "/v1/verification-runs/" + run.json().path("id").asString();
    }

    @Test
    void restrictedKeyWorksOnItsOwnLedger() {
      assertThat(get(accountsPath(ledger.ledgerId()), restricted).status()).isEqualTo(200);
      Response posted =
          postTransaction(
              ledger.ledgerId(),
              restricted,
              "own-1",
              transfer(
                  ledger.account("BANK_CASH"), ledger.account("MERCHANT_PAYABLE"), "1.00", "USD"));
      assertThat(posted.status()).isEqualTo(201);
    }

    @Test
    void everyResourceOfAnotherLedgerIsNotFound() {
      UUID otherAccount = other.account("BANK_CASH");
      List<Response> responses =
          List.of(
              get(accountsPath(other.ledgerId()), restricted),
              get("/v1/ledgers/" + other.ledgerId() + "/trial-balance", restricted),
              get("/v1/accounts/" + otherAccount, restricted),
              get("/v1/accounts/" + otherAccount + "/balance", restricted),
              get("/v1/accounts/" + otherAccount + "/entries", restricted),
              get("/v1/transactions/" + otherTransaction, restricted),
              get(otherRunPath, restricted),
              post("/v1/ledgers/" + other.ledgerId() + "/verification-runs", restricted, null),
              postTransaction(
                  other.ledgerId(),
                  restricted,
                  "cross-1",
                  transfer(otherAccount, other.account("MERCHANT_PAYABLE"), "1.00", "USD")));

      for (Response response : responses) {
        assertThat(response.status()).as(response.text()).isEqualTo(404);
      }
    }

    @Test
    void notFoundForAnotherLedgerIsIndistinguishableFromAMissingLedger() {
      Response foreign = get(accountsPath(other.ledgerId()), restricted);
      Response missing = get(accountsPath(UUID.randomUUID()), restricted);

      assertThat(foreign.code()).isEqualTo(missing.code());
      assertThat(foreign.json().path("title").asString())
          .isEqualTo(missing.json().path("title").asString());
    }

    @Test
    void restrictedKeyCannotCreateLedgers() {
      Response response = post("/v1/ledgers", restricted, "{\"name\":\"x\",\"currency\":\"USD\"}");

      assertThat(response.status()).isEqualTo(403);
      assertThat(response.code()).isEqualTo("LEDGER_RESTRICTED_KEY");
    }
  }

  @Nested
  class Attribution {

    @Test
    void postedTransactionsRecordThePostingKey() throws Exception {
      IssuedApiKey key =
          apiKeys.issue(
              "attributed", java.util.EnumSet.of(Scope.LEDGER_POST, Scope.LEDGER_READ), null);
      Response posted =
          postTransaction(
              ledger.ledgerId(),
              key.token(),
              "attr-1",
              transfer(
                  ledger.account("BANK_CASH"), ledger.account("MERCHANT_PAYABLE"), "2.00", "USD"));
      UUID transactionId = UUID.fromString(posted.json().path("id").asString());

      assertThat(posted.json().path("createdBy").asString()).isEqualTo(key.keyId().toString());
      try (Connection owner = connectAsOwner();
          PreparedStatement query =
              owner.prepareStatement(
                  "SELECT created_by_api_key_id FROM ledger.ledger_transactions WHERE id = ?")) {
        query.setObject(1, transactionId);
        try (var rs = query.executeQuery()) {
          assertThat(rs.next()).isTrue();
          assertThat(rs.getObject(1)).isEqualTo(key.keyId());
        }
      }
    }
  }

  @Nested
  class Actuator {

    @Test
    void healthIsPublicAndShowsOnlyTheOverallStatus() {
      for (String token : java.util.Arrays.asList(null, admin)) {
        Response response = get("/actuator/health", token);
        assertThat(response.status()).isEqualTo(200);
        assertThat(response.json().propertyNames()).containsExactly("status");
        assertThat(response.json().path("status").asString()).isEqualTo("UP");
        assertThat(response.text()).doesNotContain("liveness", "readiness", "db", "components");
      }
    }

    @Test
    void healthSubpathsAreNotPublic() {
      assertThat(get("/actuator/health/db", null).status()).isEqualTo(401);
      assertThat(get("/actuator/health/liveness", null).status()).isEqualTo(401);
    }

    @Test
    void prometheusRequiresAdmin() {
      assertThat(get("/actuator/prometheus", null).status()).isEqualTo(401);
      assertThat(
              get("/actuator/prometheus", issueKey(Scope.LEDGER_READ, Scope.LEDGER_POST)).status())
          .isEqualTo(403);

      Response scrape = get("/actuator/prometheus", issueKey(Scope.LEDGER_ADMIN));
      assertThat(scrape.status()).isEqualTo(200);
      assertThat(scrape.text())
          .contains("ledger_posting_attempts_total")
          .contains("ledger_posting_retries_total{sqlstate=\"40P01\"}")
          .contains("ledger_posting_retries_total{sqlstate=\"40001\"}")
          .contains("ledger_posting_retries_total{sqlstate=\"55P03\"}");
    }
  }
}
