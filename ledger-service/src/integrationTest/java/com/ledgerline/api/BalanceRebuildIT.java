package com.ledgerline.api;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ApiIntegrationTest;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.security.Scope;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import io.micrometer.core.instrument.MeterRegistry;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.HttpMethod;
import tools.jackson.databind.JsonNode;

/**
 * Balance rebuilds: VERIFY reports a tampered balance row without changing it, REPAIR rewrites it
 * from the journal and records the values before and after, and a ledger without drift cannot be
 * repaired.
 */
class BalanceRebuildIT extends ApiIntegrationTest {

  @Autowired VerificationService verification;
  @Autowired MeterRegistry meters;

  private String admin;
  private LedgerFixture ledger;
  private UUID wallet;
  private UUID cash;

  @BeforeEach
  void fundedLedger() {
    admin = allScopesKey();
    ledger = createLedger(admin, "USD");
    wallet = ledger.account("CUSTOMER_WALLETS");
    cash = ledger.account("BANK_CASH");
    Response funded =
        postTransaction(
            ledger.ledgerId(),
            admin,
            UUID.randomUUID().toString(),
            transfer(cash, wallet, "50.00", "USD"));
    assertThat(funded.status()).as(funded.text()).isEqualTo(201);
  }

  @Test
  void ledgerWithoutDriftVerifiesCleanAndCannotBeRepaired() {
    Response verified = rebuild(null);

    assertThat(verified.status()).as(verified.text()).isEqualTo(201);
    assertThat(verified.json().path("mode").asString()).isEqualTo("VERIFY");
    assertThat(verified.json().path("differences").isEmpty()).isTrue();
    assertThat(verified.json().path("accountsChecked").asLong()).isPositive();
    assertThat(verified.headers().getLocation())
        .hasPath("/v1/balance-rebuilds/" + verified.json().path("id").asString());

    Response repaired = rebuild("REPAIR");
    assertThat(repaired.status()).as(repaired.text()).isEqualTo(409);
    assertThat(repaired.code()).isEqualTo("NO_BALANCE_DRIFT");
    assertThat(rows("REPAIR")).isZero();
    assertThat(rows("VERIFY")).isEqualTo(1);
  }

  @Test
  void discardedPendingEntriesCountTowardsTheRebuiltVersion() {
    Response hold =
        call(
            HttpMethod.POST,
            "/v1/ledgers/" + ledger.ledgerId() + "/holds",
            admin,
            Map.of("Idempotency-Key", UUID.randomUUID().toString()),
            """
            {"sourceAccountId":"%s","destinationAccountId":"%s",\
            "amount":{"amount":"5.00","currency":"USD"},"expiresAt":"%s"}\
            """
                .formatted(
                    wallet,
                    ledger.account("MERCHANT_PAYABLE"),
                    Instant.now().plus(1, ChronoUnit.HOURS)));
    assertThat(hold.status()).as(hold.text()).isEqualTo(201);
    Response released =
        call(
            HttpMethod.POST,
            "/v1/holds/" + hold.json().path("id").asString() + "/release",
            admin,
            Map.of("Idempotency-Key", UUID.randomUUID().toString()),
            "{}");
    assertThat(released.status()).as(released.text()).isEqualTo(200);

    Response verified = rebuild("VERIFY");

    assertThat(verified.json().path("differences").isEmpty()).as(verified.text()).isTrue();
  }

  @Test
  void verifyReportsATamperedBalanceAndRepairRewritesIt() throws SQLException {
    double repairsBefore = repairs();
    tamper(
        "UPDATE ledger.account_balances SET posted_credits = posted_credits + 700,"
            + " version = version + 3 WHERE account_id = ?");
    assertThat(verify().violations())
        .anySatisfy(v -> assertThat(v.invariant()).isEqualTo("INV-03"));

    Response verified = rebuild("VERIFY");
    assertThat(verified.status()).as(verified.text()).isEqualTo(201);
    JsonNode difference = verified.json().path("differences").get(0);
    assertThat(verified.json().path("differences").size()).isEqualTo(1);
    assertThat(difference.path("accountId").asString()).isEqualTo(wallet.toString());
    assertThat(difference.path("materialized").path("postedCredits").asLong()).isEqualTo(5_700);
    assertThat(difference.path("materialized").path("version").asLong()).isEqualTo(4);
    assertThat(difference.path("rebuilt").path("postedCredits").asLong()).isEqualTo(5_000);
    assertThat(difference.path("rebuilt").path("version").asLong()).isEqualTo(1);
    assertThat(verified.json().path("repairedAccounts").asInt()).isZero();
    assertThat(postedCredits()).as("VERIFY changes nothing").isEqualTo(5_700);

    Response repaired = rebuild("REPAIR");
    assertThat(repaired.status()).as(repaired.text()).isEqualTo(201);
    assertThat(repaired.json().path("repairedAccounts").asInt()).isEqualTo(1);
    assertThat(
            repaired
                .json()
                .path("differences")
                .get(0)
                .path("materialized")
                .path("postedCredits")
                .asLong())
        .isEqualTo(5_700);
    assertThat(postedCredits()).isEqualTo(5_000);
    assertThat(balanceVersion()).isEqualTo(1);
    assertThat(repairs() - repairsBefore).isEqualTo(1.0);

    assertThat(verify().violations()).isEmpty();
    assertThat(rebuild("VERIFY").json().path("differences").isEmpty()).isTrue();
    Response fetched = get(repaired.headers().getLocation().getPath(), admin);
    assertThat(fetched.status()).isEqualTo(200);
    assertThat(fetched.json().path("mode").asString()).isEqualTo("REPAIR");
    assertThat(fetched.json().path("requestedBy").asString()).isNotBlank();
    assertThat(rows("REPAIR")).isEqualTo(1);

    Response posted =
        postTransaction(
            ledger.ledgerId(),
            admin,
            UUID.randomUUID().toString(),
            transfer(cash, wallet, "1.00", "USD"));
    assertThat(posted.status()).as("postings continue after a repair").isEqualTo(201);
    assertThat(verify().violations()).isEmpty();
  }

  @Test
  void rebuildsRequireAdminScopeAndTheKeysLedger() {
    String readPost = issueKey(Scope.LEDGER_READ, Scope.LEDGER_POST);
    assertThat(post(path(), readPost, null).status()).isEqualTo(403);

    LedgerFixture other = createLedger(admin, "USD");
    String scoped =
        issueKeyForLedger(other.ledgerId(), Scope.LEDGER_ADMIN, Scope.LEDGER_READ).token();
    Response foreign = post(path(), scoped, null);
    assertThat(foreign.status()).isEqualTo(404);

    Response own = rebuild(null);
    assertThat(get(own.headers().getLocation().getPath(), scoped).status()).isEqualTo(404);
    assertThat(get(own.headers().getLocation().getPath(), readPost).status()).isEqualTo(403);
  }

  private Response rebuild(String mode) {
    return post(path(), admin, mode == null ? null : "{\"mode\":\"" + mode + "\"}");
  }

  private String path() {
    return "/v1/ledgers/" + ledger.ledgerId() + "/balance-rebuilds";
  }

  private VerificationRun verify() {
    return verification.run(
        LedgerId.of(ledger.ledgerId()), VerificationRun.Trigger.ON_DEMAND, null);
  }

  private double repairs() {
    return meters.counter("ledger.balance.repairs").count();
  }

  private void tamper(String sql) throws SQLException {
    try (Connection owner = connectAsOwner();
        PreparedStatement statement = owner.prepareStatement(sql)) {
      statement.setObject(1, wallet);
      assertThat(statement.executeUpdate()).isEqualTo(1);
    }
  }

  private long postedCredits() {
    return single(
        "SELECT posted_credits FROM ledger.account_balances WHERE account_id = ?", wallet);
  }

  private long balanceVersion() {
    return single("SELECT version FROM ledger.account_balances WHERE account_id = ?", wallet);
  }

  private long rows(String mode) {
    return single(
        "SELECT count(*) FROM ledger.balance_rebuilds WHERE ledger_id = ? AND mode = '"
            + mode
            + "'",
        ledger.ledgerId());
  }

  private static long single(String sql, UUID parameter) {
    try (Connection owner = connectAsOwner();
        PreparedStatement statement = owner.prepareStatement(sql)) {
      statement.setObject(1, parameter);
      try (ResultSet rs = statement.executeQuery()) {
        rs.next();
        return rs.getLong(1);
      }
    } catch (SQLException e) {
      throw new IllegalStateException(e);
    }
  }
}
