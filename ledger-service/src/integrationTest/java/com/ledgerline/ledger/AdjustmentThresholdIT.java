package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.ApiIntegrationTest;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.security.Scope;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.UUID;
import javax.sql.DataSource;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.postgresql.util.PSQLException;
import org.springframework.beans.factory.annotation.Autowired;

class AdjustmentThresholdIT extends ApiIntegrationTest {

  @Autowired VerificationService verification;
  @Autowired DataSource dataSource;

  private String token;
  private LedgerFixture usd;

  @BeforeEach
  void setUp() {
    token = allScopesKey();
    usd = createLedger(token, "USD");
  }

  private String adjustment(String amount) {
    return """
    {"kind":"ADJUSTMENT","reason":"suspense clean-up","entries":[\
    {"accountId":"%s","direction":"DEBIT","amount":{"amount":"%s","currency":"USD"}},\
    {"accountId":"%s","direction":"CREDIT","amount":{"amount":"%s","currency":"USD"}}]}\
    """
        .formatted(usd.account("WRITE_OFF_EXPENSE"), amount, usd.account("SUSPENSE"), amount);
  }

  private Response postAdjustment(String amount) {
    return postTransaction(usd.ledgerId(), token, UUID.randomUUID().toString(), adjustment(amount));
  }

  private long adjustments() {
    return count(
        "SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = '"
            + usd.ledgerId()
            + "' AND kind = 'ADJUSTMENT'");
  }

  private static long count(String sql) {
    try (Connection owner = connectAsOwner();
        Statement statement = owner.createStatement();
        var rs = statement.executeQuery(sql)) {
      rs.next();
      return rs.getLong(1);
    } catch (SQLException e) {
      throw new IllegalStateException(e);
    }
  }

  private void assertVerifiesClean() {
    VerificationRun run =
        verification.run(LedgerId.of(usd.ledgerId()), VerificationRun.Trigger.ON_DEMAND, null);
    assertThat(run.violations()).isEmpty();
  }

  @Test
  void withNoThresholdEveryDirectAdjustmentNeedsAnApproval() {
    Response smallest = postAdjustment("0.01");

    assertThat(smallest.status()).as(smallest.text()).isEqualTo(422);
    assertThat(smallest.code()).isEqualTo("ADJUSTMENT_REQUIRES_APPROVAL");
    assertThat(adjustments()).isZero();
  }

  @Test
  void aThresholdExemptsOnlyAdjustmentsUpToItInItsCurrencyAndTheLatestThresholdApplies()
      throws SQLException {
    setAdjustmentThreshold(usd.ledgerId(), "EUR", 1_000_000);
    assertThat(postAdjustment("0.01").code()).isEqualTo("ADJUSTMENT_REQUIRES_APPROVAL");

    setAdjustmentThreshold(usd.ledgerId(), "USD", 100);
    Response atThreshold = postAdjustment("1.00");
    assertThat(atThreshold.status()).as(atThreshold.text()).isEqualTo(201);
    Response above = postAdjustment("1.01");
    assertThat(above.status()).as(above.text()).isEqualTo(422);
    assertThat(above.code()).isEqualTo("ADJUSTMENT_REQUIRES_APPROVAL");

    setAdjustmentThreshold(usd.ledgerId(), "USD", 0);
    assertThat(postAdjustment("0.01").code()).isEqualTo("ADJUSTMENT_REQUIRES_APPROVAL");
    assertThat(adjustments()).isEqualTo(1);
    assertVerifiesClean();
  }

  @Test
  void anAdjustmentAboveTheThresholdPostsThroughAnExecutedApproval() {
    Response proposed =
        postIdempotent(
            "/v1/ledgers/" + usd.ledgerId() + "/approval-requests",
            token,
            UUID.randomUUID().toString(),
            """
            {"action":"ADJUSTMENT","reason":"suspense clean-up","adjustment":{"entries":[\
            {"accountId":"%s","direction":"DEBIT","amount":{"amount":"5.00","currency":"USD"}},\
            {"accountId":"%s","direction":"CREDIT","amount":{"amount":"5.00","currency":"USD"}}]}}\
            """
                .formatted(usd.account("WRITE_OFF_EXPENSE"), usd.account("SUSPENSE")));
    assertThat(proposed.status()).as(proposed.text()).isEqualTo(201);

    Response approved =
        postIdempotent(
            "/v1/approval-requests/" + proposed.json().path("id").asString() + "/approve",
            issueKey(Scope.LEDGER_READ, Scope.LEDGER_APPROVE),
            UUID.randomUUID().toString(),
            null);

    assertThat(approved.status()).as(approved.text()).isEqualTo(200);
    assertThat(approved.json().path("status").asString()).isEqualTo("EXECUTED");
    assertThat(adjustments()).isEqualTo(1);
    assertVerifiesClean();
  }

  @Test
  void onlyTheOwnerRecordsThresholdsAndRecordedThresholdsAreRetained() throws SQLException {
    try (Connection app = dataSource.getConnection();
        Statement statement = app.createStatement()) {
      assertThatThrownBy(() ->
              statement.execute(
                  "INSERT INTO ledger.adjustment_thresholds"
                      + " (ledger_id, currency, adjustment_threshold_minor, reason) VALUES ('"
                      + usd.ledgerId()
                      + "', 'USD', 1000000, 'raised by the application')"))
          .isInstanceOfSatisfying(
              PSQLException.class, e -> assertThat(e.getSQLState()).isEqualTo("42501"));
    }

    setAdjustmentThreshold(usd.ledgerId(), "USD", 100);
    try (Connection owner = connectAsOwner();
        Statement statement = owner.createStatement()) {
      for (String sql :
          new String[] {
            "UPDATE ledger.adjustment_thresholds SET adjustment_threshold_minor = 1000000"
                + " WHERE ledger_id = '"
                + usd.ledgerId()
                + "'",
            "DELETE FROM ledger.adjustment_thresholds WHERE ledger_id = '" + usd.ledgerId() + "'",
            "UPDATE ledger.approval_policy SET all_adjustments_from = now() + interval '1 day'",
            "DELETE FROM ledger.approval_policy"
          }) {
        assertThatThrownBy(() -> statement.execute(sql))
            .isInstanceOfSatisfying(
                PSQLException.class, e -> assertThat(e.getSQLState()).isEqualTo("LL160"));
      }
      assertThatThrownBy(() ->
              statement.execute(
                  "INSERT INTO ledger.adjustment_thresholds"
                      + " (ledger_id, currency, adjustment_threshold_minor, reason) VALUES ('"
                      + usd.ledgerId()
                      + "', 'USD', -1, 'negative')"))
          .isInstanceOfSatisfying(
              PSQLException.class, e -> assertThat(e.getSQLState()).isEqualTo("23514"));
    }
  }

  @Test
  void theDatabaseRejectsAnUnapprovedAdjustmentAboveTheThresholdAndTheVerifierReportsOneAboveIt()
      throws SQLException {
    setAdjustmentThreshold(usd.ledgerId(), "USD", 100);
    assertThat(forgedAdjustment(100)).isEqualTo("accepted");
    assertThat(forgedAdjustment(101)).startsWith("LL170:");
    assertVerifiesClean();

    Response posted = postAdjustment("1.00");
    assertThat(posted.status()).as(posted.text()).isEqualTo(201);
    assertVerifiesClean();
    try (Connection owner = connectAsOwner();
        Statement statement = owner.createStatement()) {
      owner.setAutoCommit(false);
      statement.execute(
          "ALTER TABLE ledger.adjustment_thresholds DISABLE TRIGGER adjustment_thresholds_guarded");
      statement.execute(
          "UPDATE ledger.adjustment_thresholds SET adjustment_threshold_minor = 99"
              + " WHERE ledger_id = '"
              + usd.ledgerId()
              + "'");
      statement.execute(
          "ALTER TABLE ledger.adjustment_thresholds ENABLE TRIGGER adjustment_thresholds_guarded");
      owner.commit();
    }
    VerificationRun run =
        verification.run(LedgerId.of(usd.ledgerId()), VerificationRun.Trigger.ON_DEMAND, null);
    assertThat(run.violations())
        .anySatisfy(v -> {
          assertThat(v.invariant()).isEqualTo("INV-49");
          assertThat(v.check()).isEqualTo("protected_adjustment_approved");
          assertThat(v.detail()).containsEntry("reason", "NO_EXECUTED_APPROVAL");
        });
  }

  /**
   * Writes an unapproved adjustment of {@code minor} between two unprotected accounts with plain
   * SQL, bypassing the posting service, runs the approval trigger at once and rolls back. Returns
   * "accepted", or the rejection's SQL state and message.
   */
  private String forgedAdjustment(long minor) throws SQLException {
    UUID txn = UUID.randomUUID();
    try (Connection owner = connectAsOwner();
        Statement statement = owner.createStatement()) {
      owner.setAutoCommit(false);
      try {
        statement.execute(
            "INSERT INTO ledger.ledger_transactions (id, ledger_id, description, kind, status,"
                + " reason, effective_at, created_by_api_key_id) SELECT '"
                + txn
                + "', l.id, 'forged', 'ADJUSTMENT', 'POSTED', 'forged', now(),"
                + " (SELECT k.id FROM ledger.api_keys k ORDER BY k.created_at LIMIT 1)"
                + " FROM ledger.ledgers l WHERE l.id = '"
                + usd.ledgerId()
                + "'");
        for (String[] side :
            new String[][] {
              {usd.account("WRITE_OFF_EXPENSE").toString(), "DEBIT"},
              {usd.account("SUSPENSE").toString(), "CREDIT"}
            }) {
          statement.execute(
              "INSERT INTO ledger.entries (id, transaction_id, ledger_id, account_id, currency,"
                  + " direction, amount_minor, status, effective_at, account_version)"
                  + " SELECT gen_random_uuid(), '"
                  + txn
                  + "', '"
                  + usd.ledgerId()
                  + "', '"
                  + side[0]
                  + "', 'USD', '"
                  + side[1]
                  + "', "
                  + minor
                  + ", 'POSTED', t.effective_at, b.version + 1"
                  + " FROM ledger.ledger_transactions t, ledger.account_balances b"
                  + " WHERE t.id = '"
                  + txn
                  + "' AND b.account_id = '"
                  + side[0]
                  + "'");
        }
        statement.execute(
            "SET CONSTRAINTS ledger.ledger_transactions_protected_adjustment IMMEDIATE");
        owner.rollback();
        return "accepted";
      } catch (PSQLException e) {
        owner.rollback();
        return e.getSQLState() + ": " + e.getMessage();
      }
    }
  }
}
