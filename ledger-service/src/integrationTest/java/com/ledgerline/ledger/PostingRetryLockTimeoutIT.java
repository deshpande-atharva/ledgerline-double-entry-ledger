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
import java.time.Duration;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;

/**
 * A balance row held by another transaction makes the first attempt fail with lock_timeout (55P03).
 * The attempt is retried as a new transaction and succeeds once the holder releases.
 */
@SpringBootTest(
    webEnvironment = SpringBootTest.WebEnvironment.NONE,
    properties = {
      "ledgerline.posting.lock-timeout=300ms",
      "ledgerline.posting.retry.max-attempts=3",
      "ledgerline.posting.retry.initial-backoff=200ms"
    })
class PostingRetryLockTimeoutIT extends SpringIntegrationTest {

  @Autowired TransactionSubmissionService submissions;
  @Autowired LedgerSetupService setup;
  @Autowired MeterRegistry meters;
  @Autowired JdbcClient jdbc;

  @Test
  void lockTimeoutIsRetriedAndThePostingTakesEffectOnce() throws Exception {
    RetryHarness harness = new RetryHarness(submissions, meters);
    LedgerChart chart = setup.createLedger("retry-55p03", CurrencyCode.of("USD"));
    AccountId cash = chart.account(ChartOfAccountsTemplate.BANK_CASH).id();
    AccountId payable = chart.account(ChartOfAccountsTemplate.MERCHANT_PAYABLE).id();
    double before = harness.retries("55P03");

    SubmissionOutcome outcome;
    try (Connection holder = connectAsOwner()) {
      holder.setAutoCommit(false);
      try (PreparedStatement lock =
          holder.prepareStatement(
              "SELECT 1 FROM ledger.account_balances WHERE account_id = ? FOR UPDATE")) {
        lock.setObject(1, payable.value());
        lock.executeQuery().close();
      }

      CompletableFuture<SubmissionOutcome> submission =
          CompletableFuture.supplyAsync(() ->
              harness.transfer(TestPrincipals.SYSTEM, chart.ledger().id(), cash, payable, 500));
      awaitAtLeast(() -> harness.retries("55P03"), before + 1, Duration.ofSeconds(10));
      assertThat(submission).isNotDone();
      holder.rollback();
      outcome = submission.get(30, TimeUnit.SECONDS);
    }

    double retried = harness.retries("55P03") - before;
    assertThat(retried).isBetween(1.0, 2.0);
    assertThat(outcome.replayed()).isFalse();
    long transactions =
        jdbc.sql("SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = :id")
            .param("id", chart.ledger().id().value())
            .query(Long.class)
            .single();
    assertThat(transactions).isEqualTo(1);
    long keys =
        jdbc.sql("SELECT count(*) FROM ledger.idempotency_keys WHERE ledger_id = :id")
            .param("id", chart.ledger().id().value())
            .query(Long.class)
            .single();
    assertThat(keys).isEqualTo(1);
  }

  static void awaitAtLeast(java.util.function.DoubleSupplier value, double target, Duration timeout)
      throws InterruptedException {
    long deadline = System.nanoTime() + timeout.toNanos();
    while (value.getAsDouble() < target) {
      if (System.nanoTime() > deadline) {
        throw new AssertionError("value did not reach " + target + ": " + value.getAsDouble());
      }
      Thread.sleep(10);
    }
  }
}
