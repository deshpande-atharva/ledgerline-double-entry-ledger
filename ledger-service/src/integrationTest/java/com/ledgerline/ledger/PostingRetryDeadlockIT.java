package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.SubmissionOutcome;
import com.ledgerline.ledger.application.TransactionSubmissionService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.shared.money.CurrencyCode;
import io.micrometer.core.instrument.MeterRegistry;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.time.Duration;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;

/**
 * A real deadlock between a posting and a raw-SQL session that locks in descending order, which the
 * application never does. The raw session takes the higher row; the posting locks the lower row and
 * waits for the higher; the raw session then requests the lower row. The posting has waited longer,
 * so its deadlock check runs first and it is the victim (40P01). The retry then succeeds.
 */
@SpringBootTest(
    webEnvironment = SpringBootTest.WebEnvironment.NONE,
    properties = {"ledgerline.posting.lock-timeout=20s", "ledgerline.posting.retry.max-attempts=3"})
class PostingRetryDeadlockIT extends SpringIntegrationTest {

  @Autowired TransactionSubmissionService submissions;
  @Autowired LedgerSetupService setup;
  @Autowired MeterRegistry meters;
  @Autowired JdbcClient jdbc;

  @Test
  void deadlockVictimIsRetriedAndThePostingTakesEffectOnce() throws Exception {
    RetryHarness harness = new RetryHarness(submissions, meters);
    LedgerChart chart = setup.createLedger("retry-40p01", CurrencyCode.of("USD"));
    AccountId cash = chart.account(ChartOfAccountsTemplate.BANK_CASH).id();
    AccountId payable = chart.account(ChartOfAccountsTemplate.MERCHANT_PAYABLE).id();
    List<UUID> ordered =
        jdbc.sql(
                "SELECT account_id FROM ledger.account_balances WHERE account_id IN (:a, :b)"
                    + " ORDER BY account_id")
            .param("a", cash.value())
            .param("b", payable.value())
            .query(UUID.class)
            .list();
    UUID lower = ordered.get(0);
    UUID higher = ordered.get(1);
    double deadlocksBefore = harness.retries("40P01");

    SubmissionOutcome outcome;
    try (Connection raw = connectAsOwner()) {
      raw.setAutoCommit(false);
      lock(raw, higher);

      CompletableFuture<SubmissionOutcome> submission =
          CompletableFuture.supplyAsync(() ->
              harness.transfer(TestPrincipals.SYSTEM, chart.ledger().id(), cash, payable, 700));
      awaitBlockedLockRequests(raw, 1, Duration.ofSeconds(10));

      lock(raw, lower);
      PostingRetryLockTimeoutIT.awaitAtLeast(
          () -> harness.retries("40P01"), deadlocksBefore + 1, Duration.ofSeconds(10));
      raw.rollback();
      outcome = submission.get(30, TimeUnit.SECONDS);
    }

    assertThat(harness.retries("40P01")).isEqualTo(deadlocksBefore + 1);
    assertThat(outcome.replayed()).isFalse();
    long transactions =
        jdbc.sql("SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = :id")
            .param("id", chart.ledger().id().value())
            .query(Long.class)
            .single();
    assertThat(transactions).isEqualTo(1);
  }

  private static void lock(Connection connection, UUID accountId) throws Exception {
    try (PreparedStatement lock =
        connection.prepareStatement(
            "SELECT 1 FROM ledger.account_balances WHERE account_id = ? FOR UPDATE")) {
      lock.setObject(1, accountId);
      lock.executeQuery().close();
    }
  }

  private static void awaitBlockedLockRequests(Connection connection, int count, Duration timeout)
      throws Exception {
    long deadline = System.nanoTime() + timeout.toNanos();
    while (true) {
      try (PreparedStatement query =
              connection.prepareStatement("SELECT count(*) FROM pg_locks WHERE NOT granted");
          ResultSet rs = query.executeQuery()) {
        rs.next();
        if (rs.getInt(1) >= count) {
          return;
        }
      }
      if (System.nanoTime() > deadline) {
        throw new AssertionError("no blocked lock request observed");
      }
      Thread.sleep(10);
    }
  }
}
