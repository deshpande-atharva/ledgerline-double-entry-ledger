package com.ledgerline.verification;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;

/** The invariant verifier passes on consistent ledgers and reports tampering it can see. */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class VerificationIT extends SpringIntegrationTest {

  private static final CurrencyCode USD = CurrencyCode.of("USD");

  @Autowired VerificationService verification;
  @Autowired PostingService posting;
  @Autowired LedgerSetupService setup;
  @Autowired MeterRegistry meters;

  private LedgerChart chart;
  private AccountId cash;
  private AccountId payable;
  private AccountId wallet;
  private AccountId fees;

  @BeforeEach
  void createLedger() {
    chart = setup.createLedger("verification-" + UUID.randomUUID(), USD);
    cash = chart.account(ChartOfAccountsTemplate.BANK_CASH).id();
    payable = chart.account(ChartOfAccountsTemplate.MERCHANT_PAYABLE).id();
    wallet = chart.account(ChartOfAccountsTemplate.CUSTOMER_WALLETS).id();
    fees = chart.account(ChartOfAccountsTemplate.FEE_REVENUE).id();
  }

  private PostingResult transfer(AccountId debit, AccountId credit, long amount) {
    return posting.post(
        TestPrincipals.SYSTEM,
        new PostingCommand(
            chart.ledger().id(),
            "transfer",
            null,
            List.of(
                EntryLine.debit(debit, Money.of(amount, USD)),
                EntryLine.credit(credit, Money.of(amount, USD)))));
  }

  private VerificationRun verify() {
    return verification.run(chart.ledger().id(), VerificationRun.Trigger.ON_DEMAND, null);
  }

  private double gauge() {
    Gauge gauge =
        meters
            .find("ledger.invariant.violations")
            .tag("ledger", chart.ledger().id().value().toString())
            .gauge();
    return gauge == null ? Double.NaN : gauge.value();
  }

  @Test
  void consistentLedgerPassesOnARepeatableReadSnapshot() {
    transfer(cash, payable, 1_000);
    transfer(cash, wallet, 500);
    transfer(wallet, fees, 200);

    VerificationRun run = verify();

    assertThat(run.status()).isEqualTo(VerificationRun.Status.PASSED);
    assertThat(run.violations()).isEmpty();
    assertThat(run.snapshotIsolation()).isEqualTo("repeatable read, read only");
    assertThat(run.transactionsChecked()).isEqualTo(3);
    assertThat(run.entriesChecked()).isEqualTo(6);
    assertThat(run.accountsChecked()).isEqualTo(chart.accountsByCode().size());
    assertThat(verification.find(run.id())).contains(run);
    assertThat(gauge()).isZero();
  }

  @Test
  void tamperedMaterializedBalanceIsReported() throws SQLException {
    transfer(cash, payable, 1_000);
    ownerUpdate(
        "UPDATE ledger.account_balances SET posted_debits = posted_debits + 5 WHERE account_id = ?",
        cash.value());

    VerificationRun run = verify();

    assertThat(run.status()).isEqualTo(VerificationRun.Status.FAILED);
    assertThat(run.violations())
        .anySatisfy(v -> {
          assertThat(v.invariant()).isEqualTo("INV-03");
          assertThat(v.detail()).containsEntry("accountId", cash.value().toString());
        });
    assertThat(run.violations()).allSatisfy(v -> assertThat(v.invariant()).isEqualTo("INV-03"));
    assertThat(gauge()).isEqualTo(run.violations().size());
    assertThat(verification.find(run.id()).orElseThrow().violations()).isEqualTo(run.violations());
  }

  @Test
  void unbalancedTransactionWrittenWithTriggersDisabledIsReported() throws SQLException {
    transfer(cash, payable, 1_000);
    UUID transaction = UUID.randomUUID();
    try (Connection owner = connectAsOwner()) {
      owner.setAutoCommit(false);
      execute(owner, "ALTER TABLE ledger.entries DISABLE TRIGGER entries_transaction_balanced");
      execute(
          owner,
          "ALTER TABLE ledger.ledger_transactions DISABLE TRIGGER ledger_transactions_has_entries");
      execute(
          owner,
          "ALTER TABLE ledger.ledger_transactions"
              + " DISABLE TRIGGER ledger_transactions_outbox_complete");
      try (PreparedStatement insert =
          owner.prepareStatement(
              "INSERT INTO ledger.ledger_transactions (id, ledger_id, status, effective_at,"
                  + " created_by_api_key_id) VALUES (?, ?, 'POSTED', now(), ?)")) {
        insert.setObject(1, transaction);
        insert.setObject(2, chart.ledger().id().value());
        insert.setObject(3, TestPrincipals.SYSTEM_KEY_ID);
        insert.executeUpdate();
      }
      execute(owner, "ALTER TABLE ledger.entries ENABLE TRIGGER entries_transaction_balanced");
      execute(
          owner,
          "ALTER TABLE ledger.ledger_transactions ENABLE TRIGGER ledger_transactions_has_entries");
      execute(
          owner,
          "ALTER TABLE ledger.ledger_transactions"
              + " ENABLE TRIGGER ledger_transactions_outbox_complete");
      owner.commit();
    }

    VerificationRun run = verify();

    assertThat(run.violations())
        .anySatisfy(v -> {
          assertThat(v.invariant()).isEqualTo("INV-01");
          assertThat(v.detail())
              .containsEntry("transactionId", transaction.toString())
              .containsEntry("reason", "FEWER_THAN_TWO_ENTRIES");
        });
  }

  @Test
  void idempotencyKeyPointingAtAnotherLedgersTransactionIsReported() throws SQLException {
    LedgerChart other = setup.createLedger("verification-other-" + UUID.randomUUID(), USD);
    PostingResult foreign =
        posting.post(
            TestPrincipals.SYSTEM,
            new PostingCommand(
                other.ledger().id(),
                "foreign",
                null,
                List.of(
                    EntryLine.debit(
                        other.account(ChartOfAccountsTemplate.BANK_CASH).id(), Money.of(1, USD)),
                    EntryLine.credit(
                        other.account(ChartOfAccountsTemplate.MERCHANT_PAYABLE).id(),
                        Money.of(1, USD)))));
    ownerUpdate(
        "INSERT INTO ledger.idempotency_keys (api_key_id, idempotency_key, ledger_id,"
            + " operation, request_fingerprint, transaction_id, response_status, response_body,"
            + " completed_at, resource_type, resource_id, response_location)"
            + " VALUES (?, 'cross-ledger', ?, 'POST_TRANSACTION', decode(repeat('cd', 32), 'hex'),"
            + " ?, 201, '{}', now(), 'TRANSACTION', ?, ?)",
        TestPrincipals.SYSTEM_KEY_ID,
        chart.ledger().id().value(),
        foreign.transactionId().value(),
        foreign.transactionId().value(),
        "/v1/transactions/" + foreign.transactionId().value());

    VerificationRun run = verify();

    assertThat(run.violations())
        .singleElement()
        .satisfies(v -> {
          assertThat(v.invariant()).isEqualTo("INV-05");
          assertThat(v.detail())
              .containsEntry("idempotencyKey", "cross-ledger")
              .containsEntry("reason", "LEDGER_MISMATCH");
        });
  }

  @Test
  void unknownLedgerIsRejected() {
    assertThat(
            org.assertj.core.api.Assertions.catchThrowableOfType(
                LedgerException.class,
                () ->
                    verification.run(
                        com.ledgerline.ledger.domain.LedgerId.random(),
                        VerificationRun.Trigger.ON_DEMAND,
                        null)))
        .extracting(LedgerException::code)
        .isEqualTo(LedgerErrorCode.LEDGER_NOT_FOUND);
  }

  /**
   * Verification runs repeatedly while postings commit concurrently. Each run reads balance rows
   * and entry totals in separate statements, so only a single snapshot keeps them consistent.
   */
  @Test
  void verificationDuringConcurrentPostingsNeverReportsViolations() throws Exception {
    transfer(cash, wallet, 100_000);
    int posters = 8;
    int postingsPerThread = 150;
    List<AccountId> accounts = List.of(cash, payable, wallet, fees);
    AtomicInteger posted = new AtomicInteger(1);
    AtomicInteger rejected = new AtomicInteger();
    AtomicBoolean postingDone = new AtomicBoolean();
    List<VerificationRun> runs = new ArrayList<>();
    ExecutorService pool = Executors.newFixedThreadPool(posters + 1);
    CountDownLatch start = new CountDownLatch(1);
    try {
      List<Future<?>> futures = new ArrayList<>();
      for (int t = 0; t < posters; t++) {
        futures.add(
            pool.submit(() -> {
              start.await();
              ThreadLocalRandom random = ThreadLocalRandom.current();
              for (int i = 0; i < postingsPerThread; i++) {
                AccountId debit = accounts.get(random.nextInt(accounts.size()));
                AccountId credit = accounts.get(random.nextInt(accounts.size()));
                if (debit.equals(credit)) {
                  credit = accounts.get((accounts.indexOf(debit) + 1) % accounts.size());
                }
                try {
                  transfer(debit, credit, 1 + random.nextInt(500));
                  posted.incrementAndGet();
                } catch (LedgerException e) {
                  assertThat(e.code()).isEqualTo(LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
                  rejected.incrementAndGet();
                }
              }
              return null;
            }));
      }
      Future<?> verifier =
          pool.submit(() -> {
            start.await();
            while (!postingDone.get()) {
              runs.add(verify());
            }
            return null;
          });
      start.countDown();
      for (Future<?> f : futures) {
        f.get(5, TimeUnit.MINUTES);
      }
      postingDone.set(true);
      verifier.get(1, TimeUnit.MINUTES);
    } finally {
      pool.shutdownNow();
    }

    VerificationRun last = verify();
    assertThat(runs).hasSizeGreaterThanOrEqualTo(5);
    assertThat(runs).allSatisfy(r -> assertThat(r.violations()).as(r.toString()).isEmpty());
    assertThat(runs.stream().map(VerificationRun::transactionsChecked).distinct().count())
        .as("runs observed different points in the posting stream")
        .isGreaterThan(1);
    assertThat(last.violations()).isEmpty();
    assertThat(last.transactionsChecked()).isEqualTo(posted.get());
    assertThat(last.entriesChecked()).isEqualTo(2L * posted.get());
    System.out.printf(
        "concurrent verification: %d runs, %d postings committed, %d rejected, 0 violations%n",
        runs.size(), posted.get(), rejected.get());
  }

  private static void ownerUpdate(String sql, Object... params) throws SQLException {
    try (Connection owner = connectAsOwner();
        PreparedStatement statement = owner.prepareStatement(sql)) {
      for (int i = 0; i < params.length; i++) {
        statement.setObject(i + 1, params[i]);
      }
      assertThat(statement.executeUpdate()).isEqualTo(1);
    }
  }

  private static void execute(Connection connection, String sql) throws SQLException {
    try (var statement = connection.createStatement()) {
      statement.execute(sql);
    }
  }
}
