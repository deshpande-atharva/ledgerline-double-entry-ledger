package com.ledgerline.verification;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PeriodService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.application.ReversalService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountingPeriod;
import com.ledgerline.ledger.domain.AuthorizeHoldCommand;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;

/**
 * The verifier passes on ledgers with holds, reversals and closed periods, and reports each kind of
 * tampering with them. Tampering runs as the schema owner with the relevant triggers disabled for
 * that one statement, so only the verifier stands between it and an unnoticed inconsistency.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class VerificationLifecycleIT extends SpringIntegrationTest {

  private static final CurrencyCode USD = CurrencyCode.of("USD");
  private static final Instant JAN = Instant.parse("2021-01-01T00:00:00Z");
  private static final Instant FEB = Instant.parse("2021-02-01T00:00:00Z");

  @Autowired VerificationService verification;
  @Autowired PostingService posting;
  @Autowired LedgerSetupService setup;
  @Autowired HoldService holds;
  @Autowired ReversalService reversals;
  @Autowired PeriodService periods;

  private LedgerChart chart;
  private AccountId cash;
  private AccountId wallet;
  private AccountId merchant;

  @BeforeEach
  void createLedger() {
    chart = setup.createLedger("verification-lifecycle-" + UUID.randomUUID(), USD);
    cash = chart.account(ChartOfAccountsTemplate.BANK_CASH).id();
    wallet = chart.account(ChartOfAccountsTemplate.CUSTOMER_WALLETS).id();
    merchant = chart.account(ChartOfAccountsTemplate.MERCHANT_PAYABLE).id();
    transfer(cash, wallet, 1_000, null);
  }

  @Test
  void consistentHoldsReversalsAndClosedPeriodsVerifyClean() {
    Hold captured = authorize(100);
    holds.capture(TestPrincipals.SYSTEM, captured.id(), usd(60));
    holds.release(TestPrincipals.SYSTEM, authorize(50).id());
    authorize(25);
    reversals.reverse(
        TestPrincipals.SYSTEM, transfer(wallet, merchant, 10, null).transactionId(), null, null);
    closedPeriodWithPosting();

    assertThat(verify().violations()).isEmpty();
  }

  @Test
  void holdStateDisagreeingWithItsAuthorizationIsReported() throws SQLException {
    Hold hold = authorize(100);

    tamper(
        List.of("holds holds_lifecycle", "holds holds_consistent_with_transactions"),
        "UPDATE ledger.holds SET state = 'RELEASED', closed_at = now(), closed_by_api_key_id = ?"
            + " WHERE id = ?",
        TestPrincipals.SYSTEM_KEY_ID,
        hold.id().value());

    assertReported(
        "INV-07", "hold_consistent", "AUTHORIZATION_STATUS_MISMATCH", "holdId", hold.id().value());
  }

  @Test
  void captureTransactionNotMatchingTheCapturedAmountIsReported() throws SQLException {
    Hold hold = holds.capture(TestPrincipals.SYSTEM, authorize(100).id(), usd(60));

    tamper(
        List.of(
            "entries entries_immutable",
            "entries entries_transaction_balanced",
            "entries entries_linked_transaction_consistent"),
        "UPDATE ledger.entries SET amount_minor = 50 WHERE transaction_id = ?",
        hold.captureTransactionId().orElseThrow().value());

    assertReported(
        "INV-07", "hold_consistent", "CAPTURE_AMOUNT_MISMATCH", "holdId", hold.id().value());
  }

  @Test
  void reversalThatNoLongerMirrorsItsTargetIsReported() throws SQLException {
    PostingResult target = transfer(wallet, merchant, 50, null);
    LedgerTransaction reversal =
        reversals.reverse(TestPrincipals.SYSTEM, target.transactionId(), null, null);

    tamper(
        List.of(
            "entries entries_immutable",
            "entries entries_transaction_balanced",
            "entries entries_linked_transaction_consistent"),
        "UPDATE ledger.entries SET amount_minor = 40 WHERE transaction_id = ?",
        reversal.id().value());

    assertReported(
        "INV-08",
        "reversal_mirrors_target",
        "MIRROR_MISMATCH",
        "transactionId",
        reversal.id().value());
  }

  @Test
  void postingCreatedAfterItsPeriodClosedIsReported() throws SQLException {
    PostingResult inPeriod = closedPeriodWithPosting();

    tamper(
        List.of("ledger_transactions ledger_transactions_immutable"),
        "UPDATE ledger.ledger_transactions t SET created_at = p.closed_at + interval '1 second'"
            + " FROM ledger.accounting_periods p"
            + " WHERE t.id = ? AND p.ledger_id = t.ledger_id AND p.starts_at = ?",
        inPeriod.transactionId().value(),
        java.time.OffsetDateTime.ofInstant(JAN, java.time.ZoneOffset.UTC));

    assertReported(
        "INV-12",
        "no_posting_into_closed_period",
        "POSTED_INTO_CLOSED_PERIOD",
        "transactionId",
        inPeriod.transactionId().value());
  }

  @Test
  void closingBalanceDifferingFromTheEntriesIsReported() throws SQLException {
    closedPeriodWithPosting();
    AccountingPeriod jan = periods.periods(chart.ledger().id()).get(0);

    tamper(
        List.of("period_closing_balances period_closing_balances_guard"),
        "UPDATE ledger.period_closing_balances SET posted_credits = posted_credits + 1"
            + " WHERE period_id = ? AND account_id = ?",
        jan.id().value(),
        wallet.value());

    assertReported(
        "INV-12",
        "closing_balances_match_entries",
        "CLOSING_BALANCE_MISMATCH",
        "accountId",
        wallet.value());
  }

  private PostingResult closedPeriodWithPosting() {
    AccountingPeriod jan = periods.open(chart.ledger().id(), JAN, FEB);
    PostingResult posted = transfer(cash, wallet, 7, Instant.parse("2021-01-15T00:00:00Z"));
    periods.close(TestPrincipals.SYSTEM, jan.id());
    return posted;
  }

  private Hold authorize(long amount) {
    return holds.authorize(
        TestPrincipals.SYSTEM,
        new AuthorizeHoldCommand(
            chart.ledger().id(),
            wallet,
            merchant,
            usd(amount),
            Instant.now().plus(Duration.ofHours(1)),
            null,
            null));
  }

  private PostingResult transfer(AccountId debit, AccountId credit, long amount, Instant at) {
    return posting.post(
        TestPrincipals.SYSTEM,
        new PostingCommand(
            chart.ledger().id(),
            "transfer",
            at,
            List.of(EntryLine.debit(debit, usd(amount)), EntryLine.credit(credit, usd(amount)))));
  }

  private static Money usd(long minor) {
    return Money.of(minor, USD);
  }

  private VerificationRun verify() {
    return verification.run(chart.ledger().id(), VerificationRun.Trigger.ON_DEMAND, null);
  }

  private void assertReported(
      String invariant, String check, String reason, String subjectKey, UUID subject) {
    VerificationRun run = verify();
    assertThat(run.violations())
        .anySatisfy(v -> {
          assertThat(v.invariant()).isEqualTo(invariant);
          assertThat(v.check()).isEqualTo(check);
          assertThat(v.detail())
              .containsEntry("reason", reason)
              .containsEntry(subjectKey, subject.toString());
        });
  }

  /** Runs one statement as the owner with the given "table trigger" pairs disabled around it. */
  private static void tamper(List<String> triggers, String sql, Object... params)
      throws SQLException {
    try (Connection owner = connectAsOwner()) {
      owner.setAutoCommit(false);
      for (String trigger : triggers) {
        String[] parts = trigger.split(" ");
        execute(owner, "ALTER TABLE ledger." + parts[0] + " DISABLE TRIGGER " + parts[1]);
      }
      try (PreparedStatement statement = owner.prepareStatement(sql)) {
        for (int i = 0; i < params.length; i++) {
          statement.setObject(i + 1, params[i]);
        }
        assertThat(statement.executeUpdate()).isPositive();
      }
      for (String trigger : triggers) {
        String[] parts = trigger.split(" ");
        execute(owner, "ALTER TABLE ledger." + parts[0] + " ENABLE TRIGGER " + parts[1]);
      }
      owner.commit();
    }
  }

  private static void execute(Connection connection, String sql) throws SQLException {
    try (var statement = connection.createStatement()) {
      statement.execute(sql);
    }
  }
}
