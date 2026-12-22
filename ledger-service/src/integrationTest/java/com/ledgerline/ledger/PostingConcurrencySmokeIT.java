package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountSpec;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Queue;
import java.util.Random;
import java.util.concurrent.ConcurrentLinkedQueue;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.concurrent.atomic.AtomicLong;
import org.junit.jupiter.api.Test;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;

/**
 * Concurrency smoke tests against the real database. Not a benchmark: wall times are logged only to
 * show the scale of the run.
 */
@SpringBootTest(
    webEnvironment = SpringBootTest.WebEnvironment.NONE,
    properties = "spring.datasource.hikari.maximum-pool-size=" + PostingConcurrencySmokeIT.POOL)
class PostingConcurrencySmokeIT extends SpringIntegrationTest {

  static final int POOL = 20;
  private static final int THREADS = 16;
  private static final int POSTINGS_PER_THREAD = 200;
  private static final int SHARED_ACCOUNTS = 5;
  private static final long SEED = 20261222L;
  private static final CurrencyCode USD = CurrencyCode.of("USD");
  private static final Logger log = LoggerFactory.getLogger(PostingConcurrencySmokeIT.class);

  @Autowired PostingService posting;
  @Autowired BalanceService balances;
  @Autowired LedgerSetupService setup;
  @Autowired JdbcClient jdbc;

  @Test
  void overlappingPostingsInOppositeListedOrderNeitherDeadlockNorDrift() throws Exception {
    LedgerChart chart = setup.createLedger("concurrency-a", USD);
    LedgerId ledgerId = chart.ledger().id();
    List<AccountId> accounts = new ArrayList<>();
    for (int i = 0; i < SHARED_ACCOUNTS; i++) {
      accounts.add(
          setup
              .openAccount(
                  ledgerId,
                  new AccountSpec(
                      "SHARED_" + i,
                      "Shared " + i,
                      AccountType.ASSET,
                      NormalBalance.DEBIT,
                      USD,
                      true))
              .id());
    }
    long deadlocksBefore = deadlocks();
    AtomicInteger succeeded = new AtomicInteger();
    AtomicLong entriesWritten = new AtomicLong();
    Queue<Throwable> failures = new ConcurrentLinkedQueue<>();

    long started = System.nanoTime();
    runConcurrently(
        THREADS,
        thread -> {
          Random random = new Random(SEED + thread);
          for (int i = 0; i < POSTINGS_PER_THREAD; i++) {
            List<EntryLine> lines = randomLines(random, accounts, thread % 2 == 1);
            try {
              posting.post(
                  TestPrincipals.SYSTEM, new PostingCommand(ledgerId, "smoke", null, lines));
              succeeded.incrementAndGet();
              entriesWritten.addAndGet(lines.size());
            } catch (RuntimeException e) {
              failures.add(e);
            }
          }
        });
    long wallMillis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started);
    log.info(
        "Concurrency smoke (a): threads={}, postingsPerThread={}, sharedAccounts={}, pool={},"
            + " succeeded={}, failed={}, entries={}, wallMillis={}",
        THREADS,
        POSTINGS_PER_THREAD,
        SHARED_ACCOUNTS,
        POOL,
        succeeded.get(),
        failures.size(),
        entriesWritten.get(),
        wallMillis);

    assertThat(failures).isEmpty();
    assertThat(succeeded.get()).isEqualTo(THREADS * POSTINGS_PER_THREAD);
    assertThat(
            count(
                "SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = :id", ledgerId))
        .isEqualTo(succeeded.get());
    assertThat(count("SELECT count(*) FROM ledger.entries WHERE ledger_id = :id", ledgerId))
        .isEqualTo(entriesWritten.get());
    assertThat(balances.trialBalance(ledgerId)).containsExactly(Map.entry(USD, 0L));
    assertThat(balances.balanceDrift(ledgerId)).isEmpty();
    assertThat(deadlocks() - deadlocksBefore).isZero();
    for (AccountId account : accounts) {
      assertThat(balances.current(account).version())
          .isEqualTo(
              jdbc.sql("SELECT count(*) FROM ledger.entries WHERE account_id = :account")
                  .param("account", account.value())
                  .query(Long.class)
                  .single());
    }
  }

  @Test
  void concurrentDebitsOfAFundedWalletSucceedExactlyUpToTheFunding() throws Exception {
    int funded = 50;
    int attempts = 200;
    LedgerChart chart = setup.createLedger("concurrency-b", USD);
    LedgerId ledgerId = chart.ledger().id();
    Account wallet = chart.account(ChartOfAccountsTemplate.CUSTOMER_WALLETS);
    Account merchant = chart.account(ChartOfAccountsTemplate.MERCHANT_PAYABLE);
    posting.post(
        TestPrincipals.SYSTEM,
        new PostingCommand(
            ledgerId,
            "fund",
            null,
            List.of(
                EntryLine.debit(chart.account(ChartOfAccountsTemplate.BANK_CASH).id(), usd(funded)),
                EntryLine.credit(wallet.id(), usd(funded)))));
    AtomicInteger remaining = new AtomicInteger(attempts);
    AtomicInteger succeeded = new AtomicInteger();
    AtomicInteger insufficient = new AtomicInteger();
    Queue<Throwable> unexpected = new ConcurrentLinkedQueue<>();
    PostingCommand spendOne =
        new PostingCommand(
            ledgerId,
            "spend",
            null,
            List.of(EntryLine.debit(wallet.id(), usd(1)), EntryLine.credit(merchant.id(), usd(1))));

    long started = System.nanoTime();
    runConcurrently(
        THREADS,
        thread -> {
          while (remaining.getAndDecrement() > 0) {
            try {
              posting.post(TestPrincipals.SYSTEM, spendOne);
              succeeded.incrementAndGet();
            } catch (LedgerException e) {
              if (e.code() == LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE) {
                insufficient.incrementAndGet();
              } else {
                unexpected.add(e);
              }
            } catch (RuntimeException e) {
              unexpected.add(e);
            }
          }
        });
    long wallMillis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started);
    log.info(
        "Concurrency smoke (b): threads={}, funded={}, attempts={}, succeeded={}, insufficient={},"
            + " unexpected={}, wallMillis={}",
        THREADS,
        funded,
        attempts,
        succeeded.get(),
        insufficient.get(),
        unexpected.size(),
        wallMillis);

    assertThat(unexpected).isEmpty();
    assertThat(succeeded.get()).isEqualTo(funded);
    assertThat(insufficient.get()).isEqualTo(attempts - funded);
    assertThat(balances.current(wallet.id()).available()).isEqualTo(usd(0));
    assertThat(balances.current(merchant.id()).posted()).isEqualTo(usd(funded));
    assertThat(balances.trialBalance(ledgerId)).containsExactly(Map.entry(USD, 0L));
    assertThat(balances.balanceDrift(ledgerId)).isEmpty();
  }

  /**
   * Two or three distinct accounts with balanced amounts. When {@code reversed}, the lines are
   * listed in descending account order, so concurrent threads present the same accounts in opposite
   * orders.
   */
  private static List<EntryLine> randomLines(
      Random random, List<AccountId> accounts, boolean reversed) {
    List<AccountId> shuffled = new ArrayList<>(accounts);
    java.util.Collections.shuffle(shuffled, random);
    int size = 2 + random.nextInt(2);
    List<AccountId> chosen = new ArrayList<>(shuffled.subList(0, size));
    chosen.sort(
        reversed ? java.util.Comparator.reverseOrder() : java.util.Comparator.naturalOrder());
    long amount = 1 + random.nextInt(1_000);
    List<EntryLine> lines = new ArrayList<>();
    if (size == 2) {
      lines.add(EntryLine.debit(chosen.get(0), usd(amount)));
      lines.add(EntryLine.credit(chosen.get(1), usd(amount)));
    } else {
      long part = 1 + random.nextInt((int) amount);
      lines.add(EntryLine.debit(chosen.get(0), usd(amount + part)));
      lines.add(EntryLine.credit(chosen.get(1), usd(amount)));
      lines.add(EntryLine.credit(chosen.get(2), usd(part)));
    }
    return lines;
  }

  private interface Worker {
    void run(int thread) throws Exception;
  }

  private static void runConcurrently(int threads, Worker worker) throws Exception {
    ExecutorService executor = Executors.newFixedThreadPool(threads);
    CountDownLatch start = new CountDownLatch(1);
    try {
      List<Future<?>> futures = new ArrayList<>();
      for (int t = 0; t < threads; t++) {
        int thread = t;
        futures.add(
            executor.submit(() -> {
              start.await();
              worker.run(thread);
              return null;
            }));
      }
      start.countDown();
      for (Future<?> future : futures) {
        future.get(2, TimeUnit.MINUTES);
      }
    } finally {
      executor.shutdownNow();
    }
  }

  private long deadlocks() {
    return jdbc.sql("SELECT deadlocks FROM pg_stat_database WHERE datname = current_database()")
        .query(Long.class)
        .single();
  }

  private long count(String sql, LedgerId ledgerId) {
    return jdbc.sql(sql).param("id", ledgerId.value()).query(Long.class).single();
  }

  private static Money usd(long minor) {
    return Money.of(minor, USD);
  }
}
