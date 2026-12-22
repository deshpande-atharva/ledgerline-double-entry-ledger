package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.StoredResponse;
import com.ledgerline.ledger.application.TransactionSubmissionService;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountSpec;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import com.zaxxer.hikari.HikariDataSource;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.LongAdder;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;

/**
 * Concurrency study: many threads submit postings through the full submission path (idempotency key
 * claim, ordered locking, no-negative check, bounded retry) and the verifier checks the result.
 * Results are printed as observations from one local run, not benchmarks. Run with {@code ./gradlew
 * :ledger-service:concurrencyStudy}.
 */
@Tag("study")
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class ConcurrencyStudyIT extends SpringIntegrationTest {

  static final int THREADS = 32;
  static final int POSTINGS_PER_THREAD = 500;
  static final List<String> SQL_STATES = List.of("40P01", "40001", "55P03");

  private static final CurrencyCode USD = CurrencyCode.of("USD");

  @Autowired TransactionSubmissionService submissions;
  @Autowired LedgerSetupService setup;
  @Autowired VerificationService verification;
  @Autowired BalanceService balances;
  @Autowired MeterRegistry meters;
  @Autowired JdbcClient jdbc;

  /** One unit of work: a posting command, or null to skip. */
  interface Workload {
    PostingCommand next(ThreadLocalRandom random);
  }

  record Result(
      String name,
      int accounts,
      long attempted,
      long committed,
      long rejected,
      long entries,
      Duration wall,
      long p50Micros,
      long p95Micros,
      long p99Micros,
      long maxMicros,
      Map<String, Double> retries,
      VerificationRun verification) {

    double throughput() {
      return committed * 1000.0 / Math.max(1, wall.toMillis());
    }

    @Override
    public String toString() {
      return ("workload=%s accounts=%d threads=%d attempted=%d committed=%d rejected=%d"
              + " entries=%d wall_ms=%d committed_per_s=%.1f latency_us p50=%d p95=%d p99=%d"
              + " max=%d retries=%s verification=%s violations=%d")
          .formatted(
              name,
              accounts,
              THREADS,
              attempted,
              committed,
              rejected,
              entries,
              wall.toMillis(),
              throughput(),
              p50Micros,
              p95Micros,
              p99Micros,
              maxMicros,
              retries,
              verification.status(),
              verification.violations().size());
    }
  }

  private List<Account> openAccounts(LedgerId ledger, int count, boolean allowNegative) {
    List<Account> accounts = new ArrayList<>(count);
    for (int i = 0; i < count; i++) {
      boolean debitNormal = i % 2 == 0;
      accounts.add(
          setup.openAccount(
              ledger,
              new AccountSpec(
                  "STUDY_%04d".formatted(i),
                  "study account " + i,
                  debitNormal ? AccountType.ASSET : AccountType.LIABILITY,
                  debitNormal ? NormalBalance.DEBIT : NormalBalance.CREDIT,
                  USD,
                  allowNegative)));
    }
    return accounts;
  }

  private static PostingCommand command(LedgerId ledger, List<EntryLine> lines) {
    return new PostingCommand(ledger, "study", null, lines);
  }

  /**
   * A transfer between two distinct random accounts, or occasionally a four-line transfer over
   * three or four accounts. Line order is random, so concurrent transactions routinely list the
   * same accounts in opposite orders; only the lock query's ordering prevents deadlocks.
   */
  private static Workload randomTransfers(LedgerId ledger, List<Account> accounts) {
    return random -> {
      long amount = 1 + random.nextInt(10_000);
      AccountId a = accounts.get(random.nextInt(accounts.size())).id();
      AccountId b = a;
      while (b.equals(a)) {
        b = accounts.get(random.nextInt(accounts.size())).id();
      }
      List<EntryLine> lines = new ArrayList<>();
      lines.add(EntryLine.debit(a, Money.of(amount, USD)));
      if (random.nextInt(5) == 0) {
        AccountId c = accounts.get(random.nextInt(accounts.size())).id();
        AccountId d = accounts.get(random.nextInt(accounts.size())).id();
        long part = 1 + random.nextInt((int) amount);
        lines.add(EntryLine.credit(b, Money.of(amount, USD)));
        lines.add(EntryLine.debit(c, Money.of(part, USD)));
        lines.add(EntryLine.credit(d, Money.of(part, USD)));
      } else {
        lines.add(EntryLine.credit(b, Money.of(amount, USD)));
      }
      if (random.nextBoolean()) {
        java.util.Collections.reverse(lines);
      }
      return command(ledger, lines);
    };
  }

  private Result run(String name, LedgerId ledger, int accountCount, Workload workload)
      throws Exception {
    long entriesBefore = entryCount(ledger);
    long transactionsBefore = transactionCount(ledger);
    Map<String, Double> retriesBefore = retries();
    LongAdder committed = new LongAdder();
    LongAdder rejected = new LongAdder();
    LongAdder committedLines = new LongAdder();
    long[][] latencies = new long[THREADS][POSTINGS_PER_THREAD];
    ExecutorService pool = Executors.newFixedThreadPool(THREADS);
    CountDownLatch start = new CountDownLatch(1);
    List<Future<?>> futures = new ArrayList<>();
    for (int t = 0; t < THREADS; t++) {
      int thread = t;
      futures.add(
          pool.submit(() -> {
            start.await();
            ThreadLocalRandom random = ThreadLocalRandom.current();
            for (int i = 0; i < POSTINGS_PER_THREAD; i++) {
              PostingCommand command = workload.next(random);
              String key = name + "-" + UUID.randomUUID();
              long began = System.nanoTime();
              try {
                submissions.submit(
                    TestPrincipals.SYSTEM,
                    new IdempotencyKey(key),
                    fingerprint(key),
                    command,
                    tx -> new StoredResponse(201, "{\"id\":\"" + tx.id().value() + "\"}"));
                committed.increment();
                committedLines.add(command.lines().size());
              } catch (LedgerException e) {
                assertThat(e.code()).isEqualTo(LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
                rejected.increment();
              } finally {
                latencies[thread][i] = (System.nanoTime() - began) / 1_000;
              }
            }
            return null;
          }));
    }
    long began = System.nanoTime();
    start.countDown();
    try {
      for (Future<?> future : futures) {
        future.get(15, TimeUnit.MINUTES);
      }
    } finally {
      pool.shutdownNow();
    }
    Duration wall = Duration.ofNanos(System.nanoTime() - began);

    long[] all = Arrays.stream(latencies).flatMapToLong(Arrays::stream).sorted().toArray();
    VerificationRun verified = verification.run(ledger, VerificationRun.Trigger.ON_DEMAND, null);
    Map<String, Double> retriesAfter = retries();
    Map<String, Double> retried = new java.util.TreeMap<>();
    SQL_STATES.forEach(s -> retried.put(s, retriesAfter.get(s) - retriesBefore.get(s)));
    Result result =
        new Result(
            name,
            accountCount,
            (long) THREADS * POSTINGS_PER_THREAD,
            committed.sum(),
            rejected.sum(),
            entryCount(ledger) - entriesBefore,
            wall,
            percentile(all, 0.50),
            percentile(all, 0.95),
            percentile(all, 0.99),
            all[all.length - 1],
            retried,
            verified);
    System.out.println("concurrency-study " + result);

    assertThat(verified.violations()).as(verified.violations().toString()).isEmpty();
    assertThat(result.committed() + result.rejected()).isEqualTo(result.attempted());
    assertThat(transactionCount(ledger) - transactionsBefore).isEqualTo(result.committed());
    assertThat(result.entries()).isEqualTo(committedLines.sum());
    return result;
  }

  @Test
  void workloadA_highContentionAmongTenAccounts() throws Exception {
    LedgerChart chart = setup.createLedger("study-a", USD);
    List<Account> accounts = openAccounts(chart.ledger().id(), 10, true);

    Result result =
        run(
            "A",
            chart.ledger().id(),
            accounts.size(),
            randomTransfers(chart.ledger().id(), accounts));

    assertThat(result.rejected()).isZero();
  }

  @Test
  void workloadB_lowContentionAmongOneThousandAccounts() throws Exception {
    LedgerChart chart = setup.createLedger("study-b", USD);
    List<Account> accounts = openAccounts(chart.ledger().id(), 1_000, true);

    Result result =
        run(
            "B",
            chart.ledger().id(),
            accounts.size(),
            randomTransfers(chart.ledger().id(), accounts));

    assertThat(result.rejected()).isZero();
  }

  /**
   * Several no-negative wallets receive concurrent top-ups and spends. Spends that would overdraw a
   * wallet must be rejected; every committed state must keep available balances non-negative.
   */
  @Test
  void workloadC_overdraftRaceOnNoNegativeWallets() throws Exception {
    LedgerChart chart = setup.createLedger("study-c", USD);
    LedgerId ledger = chart.ledger().id();
    List<Account> wallets = new ArrayList<>();
    for (int i = 0; i < 5; i++) {
      wallets.add(
          setup.openAccount(
              ledger,
              new AccountSpec(
                  "WALLET_%02d".formatted(i),
                  "wallet " + i,
                  AccountType.LIABILITY,
                  NormalBalance.CREDIT,
                  USD,
                  false)));
    }
    AccountId funding = chart.account("BANK_CASH").id();
    AccountId merchant = chart.account("MERCHANT_PAYABLE").id();
    long initialFunding = 2_000;
    for (Account wallet : wallets) {
      submissions.submit(
          TestPrincipals.SYSTEM,
          new IdempotencyKey("fund-" + wallet.id().value()),
          fingerprint("fund-" + wallet.id().value()),
          command(
              ledger,
              List.of(
                  EntryLine.debit(funding, Money.of(initialFunding, USD)),
                  EntryLine.credit(wallet.id(), Money.of(initialFunding, USD)))),
          tx -> new StoredResponse(201, "{}"));
    }
    Workload race =
        random -> {
          AccountId wallet = wallets.get(random.nextInt(wallets.size())).id();
          long amount = 1 + random.nextInt(20);
          if (random.nextInt(10) < 6) {
            return command(
                ledger,
                List.of(
                    EntryLine.credit(merchant, Money.of(amount, USD)),
                    EntryLine.debit(wallet, Money.of(amount, USD))));
          }
          return command(
              ledger,
              List.of(
                  EntryLine.debit(funding, Money.of(amount, USD)),
                  EntryLine.credit(wallet, Money.of(amount, USD))));
        };

    Result result = run("C", ledger, wallets.size() + 2, race);

    assertThat(result.rejected())
        .as("spends outpace top-ups, so some must be rejected")
        .isPositive();
    for (Account wallet : wallets) {
      long available = balances.current(wallet.id()).available().amountMinor();
      assertThat(available).isNotNegative();
      long fromEntries =
          jdbc.sql(
                  "SELECT coalesce(sum(CASE direction WHEN 'CREDIT' THEN amount_minor"
                      + " ELSE -amount_minor END), 0) FROM ledger.entries"
                      + " WHERE account_id = :id AND status = 'POSTED'")
              .param("id", wallet.id().value())
              .query(Long.class)
              .single();
      assertThat(available).isEqualTo(fromEntries);
    }
    System.out.println(
        "concurrency-study C wallets="
            + wallets.stream()
                .map(w -> balances.current(w.id()).available().amountMinor())
                .toList());
  }

  @Test
  void connectionPoolSizeIsRecorded() {
    System.out.println(
        "concurrency-study pool maximumPoolSize="
            + ((HikariDataSource) dataSource).getMaximumPoolSize());
  }

  private long entryCount(LedgerId ledger) {
    return jdbc.sql("SELECT count(*) FROM ledger.entries WHERE ledger_id = :id")
        .param("id", ledger.value())
        .query(Long.class)
        .single();
  }

  private long transactionCount(LedgerId ledger) {
    return jdbc.sql("SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = :id")
        .param("id", ledger.value())
        .query(Long.class)
        .single();
  }

  private Map<String, Double> retries() {
    Map<String, Double> values = new java.util.HashMap<>();
    for (String state : SQL_STATES) {
      Counter counter = meters.find("ledger.posting.retries").tag("sqlstate", state).counter();
      values.put(state, counter == null ? 0.0 : counter.count());
    }
    return values;
  }

  private static long percentile(long[] sorted, double p) {
    return sorted[Math.min(sorted.length - 1, (int) Math.ceil(p * sorted.length) - 1)];
  }

  private static byte[] fingerprint(String key) {
    try {
      return java.security.MessageDigest.getInstance("SHA-256")
          .digest(key.getBytes(java.nio.charset.StandardCharsets.UTF_8));
    } catch (java.security.NoSuchAlgorithmException e) {
      throw new IllegalStateException(e);
    }
  }
}
