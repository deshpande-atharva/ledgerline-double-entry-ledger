package com.ledgerline.ledger;

import static com.ledgerline.ledger.LedgerScenario.usd;
import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PeriodService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.application.ReversalService;
import com.ledgerline.ledger.domain.AccountingPeriod;
import com.ledgerline.ledger.domain.ClosingBalance;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.HoldState;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import java.time.Duration;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.EnumMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.concurrent.Callable;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.ThreadLocalRandom;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Races between operations on holds, periods and reversals against the real database. Every
 * expected loser fails with a specific domain error; anything else, including a deadlock or
 * serialization failure, fails the test.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class LedgerLifecycleConcurrencyIT extends SpringIntegrationTest {

  private static final int HOLD_RACE_TRIALS = 40;
  private static final int CONCURRENT_CAPTURES = 8;
  private static final int CAPTURE_TRIALS = 10;
  private static final int REVERSAL_THREADS = 8;
  private static final int REVERSAL_TRIALS = 10;
  private static final int RACE_THREADS = 32;

  @Autowired LedgerSetupService setup;
  @Autowired PostingService posting;
  @Autowired HoldService holds;
  @Autowired BalanceService balances;
  @Autowired PeriodService periods;
  @Autowired ReversalService reversals;
  @Autowired VerificationService verification;
  @Autowired JdbcClient jdbc;
  @Autowired PlatformTransactionManager transactionManager;

  private LedgerScenario s;
  private ExecutorService pool;

  @BeforeEach
  void scenario() {
    s = new LedgerScenario(setup, posting, holds, balances);
    pool = Executors.newFixedThreadPool(16);
  }

  @AfterEach
  void shutdown() throws InterruptedException {
    pool.shutdownNow();
    assertThat(pool.awaitTermination(30, TimeUnit.SECONDS)).isTrue();
  }

  @Test
  void captureReleaseAndExpiryRacingOnOneHoldLeaveExactlyOneTerminalState() throws Exception {
    s.fundWallet(HOLD_RACE_TRIALS * 100L);
    Map<HoldState, Integer> outcomes = new EnumMap<>(HoldState.class);
    long captured = 0;

    for (int trial = 0; trial < HOLD_RACE_TRIALS; trial++) {
      Hold hold = s.authorize(100, Instant.now().plus(Duration.ofHours(1)));
      Instant expiryAsOf = hold.expiresAt().plusSeconds(1);
      List<Object> results =
          race(
              List.of(
                  jittered(() -> holds.capture(TestPrincipals.SYSTEM, hold.id(), usd(60))),
                  jittered(() -> holds.release(TestPrincipals.SYSTEM, hold.id())),
                  jittered(() -> holds.expireDue(expiryAsOf, 1_000))),
              LedgerErrorCode.HOLD_NOT_AUTHORIZED);

      Hold closed = holds.hold(hold.id()).orElseThrow();
      assertThat(closed.state().terminal()).isTrue();
      int winners = 0;
      if (results.get(0) instanceof Hold) {
        winners++;
        assertThat(closed.state()).isEqualTo(HoldState.CAPTURED);
      }
      if (results.get(1) instanceof Hold) {
        winners++;
        assertThat(closed.state()).isEqualTo(HoldState.RELEASED);
      }
      if (closed.state() == HoldState.EXPIRED) {
        winners++;
        assertThat(results.get(2)).isInstanceOf(Integer.class);
      }
      assertThat(winners).as("winners in trial %d", trial).isEqualTo(1);
      outcomes.merge(closed.state(), 1, Integer::sum);
      if (closed.state() == HoldState.CAPTURED) {
        captured += 60;
      }
    }

    System.out.printf("hold race: trials=%d outcomes=%s%n", HOLD_RACE_TRIALS, outcomes);
    assertThat(s.posted(s.wallet())).isEqualTo(HOLD_RACE_TRIALS * 100L - captured);
    assertThat(s.available(s.wallet())).isEqualTo(HOLD_RACE_TRIALS * 100L - captured);
    assertClean();
  }

  @Test
  void concurrentCapturesOfOneHoldSucceedExactlyOnce() throws Exception {
    s.fundWallet(CAPTURE_TRIALS * 100L);

    for (int trial = 0; trial < CAPTURE_TRIALS; trial++) {
      Hold hold = s.authorize(100);
      List<Callable<Object>> captures = new ArrayList<>();
      for (int i = 0; i < CONCURRENT_CAPTURES; i++) {
        captures.add(() -> holds.capture(TestPrincipals.SYSTEM, hold.id(), usd(100)));
      }

      List<Object> results = race(captures, LedgerErrorCode.HOLD_NOT_AUTHORIZED);

      assertThat(results).filteredOn(Hold.class::isInstance).hasSize(1);
      assertThat(results)
          .filteredOn(LedgerErrorCode.HOLD_NOT_AUTHORIZED::equals)
          .hasSize(CONCURRENT_CAPTURES - 1);
    }

    assertThat(s.posted(s.wallet())).isZero();
    assertThat(
            jdbc.sql(
                    "SELECT count(*) FROM ledger.ledger_transactions"
                        + " WHERE ledger_id = :l AND kind = 'HOLD_CAPTURE'")
                .param("l", s.ledgerId().value())
                .query(Long.class)
                .single())
        .isEqualTo(CAPTURE_TRIALS);
    assertClean();
  }

  @Test
  void periodCloseRacingPostingsAdmitsNothingAfterTheClose() throws Exception {
    Instant from = Instant.parse("2022-03-01T00:00:00Z");
    Instant to = Instant.parse("2022-04-01T00:00:00Z");
    AccountingPeriod period = periods.open(s.ledgerId(), from, to);
    AtomicInteger posted = new AtomicInteger();
    AtomicInteger rejected = new AtomicInteger();
    CountDownLatch started = new CountDownLatch(8);
    Set<Throwable> unexpected = ConcurrentHashMap.newKeySet();
    List<Future<?>> writers = new ArrayList<>();
    for (int w = 0; w < 8; w++) {
      writers.add(
          pool.submit(() -> {
            started.countDown();
            for (int i = 0; i < 60; i++) {
              Instant at =
                  from.plusSeconds(ThreadLocalRandom.current().nextLong(0, 30L * 24 * 3_600));
              try {
                posting.post(
                    TestPrincipals.SYSTEM,
                    new PostingCommand(
                        s.ledgerId(),
                        "racing",
                        at,
                        List.of(
                            EntryLine.debit(s.cash(), usd(1)),
                            EntryLine.credit(s.wallet(), usd(1)))));
                posted.incrementAndGet();
              } catch (LedgerException e) {
                if (e.code() != LedgerErrorCode.PERIOD_CLOSED) {
                  unexpected.add(e);
                }
                rejected.incrementAndGet();
              } catch (RuntimeException e) {
                unexpected.add(e);
              }
            }
          }));
    }
    started.await();
    Thread.sleep(150);
    CompletableFuture<Integer> closerPid = new CompletableFuture<>();
    AtomicInteger postedAtGateGrant = new AtomicInteger(-1);
    long closeStarted = System.nanoTime();
    Future<AccountingPeriod> closing =
        pool.submit(() ->
            new TransactionTemplate(transactionManager)
                .execute(status -> {
                  jdbc.sql("SELECT ledger.lock_period_administration(:ledger)")
                      .param("ledger", s.ledgerId().value())
                      .query((rs, n) -> 1)
                      .single();
                  closerPid.complete(
                      jdbc.sql("SELECT pg_backend_pid()").query(Integer.class).single());
                  jdbc.sql("SELECT ledger.lock_period_gate(:period, true)")
                      .param("period", period.id().value())
                      .query((rs, n) -> 1)
                      .single();
                  postedAtGateGrant.set(posted.get());
                  return periods.close(TestPrincipals.SYSTEM, period.id());
                }));
    int pid = closerPid.get(1, TimeUnit.MINUTES);
    int postedAtGateQueued = -1;
    while (postedAtGateGrant.get() < 0) {
      boolean queued =
          jdbc.sql(
                  "SELECT count(*) > 0 FROM pg_locks"
                      + " WHERE pid = :pid AND locktype = 'advisory' AND NOT granted")
              .param("pid", pid)
              .query(Boolean.class)
              .single();
      if (queued) {
        postedAtGateQueued = posted.get();
        break;
      }
    }
    AccountingPeriod closed = closing.get(2, TimeUnit.MINUTES);
    long closeMillis = (System.nanoTime() - closeStarted) / 1_000_000;
    int[] counts = {
      postedAtGateQueued < 0 ? postedAtGateGrant.get() : postedAtGateQueued, postedAtGateGrant.get()
    };
    int postedBeforeGate = counts[0];
    int postedWhileGateWaited = counts[1] - counts[0];
    for (Future<?> writer : writers) {
      writer.get(2, TimeUnit.MINUTES);
    }

    System.out.printf(
        "period close race: posted=%d rejected=%d postedBeforeGate=%d postedWhileGateWaited=%d"
            + " gateQueueObserved=%b closeMillis=%d%n",
        posted.get(),
        rejected.get(),
        postedBeforeGate,
        postedWhileGateWaited,
        postedAtGateQueued >= 0,
        closeMillis);
    assertThat(unexpected).isEmpty();
    assertThat(posted.get()).isPositive();
    assertThat(postedWhileGateWaited)
        .as("postings admitted while the close waited; at most the writers already in flight")
        .isLessThanOrEqualTo(8);
    assertThat(
            jdbc.sql(
                    "SELECT count(*) FROM ledger.ledger_transactions t"
                        + " WHERE t.ledger_id = :l AND t.status = 'POSTED'"
                        + " AND t.effective_at >= :from AND t.effective_at < :to"
                        + " AND t.created_at > :closedAt")
                .param("l", s.ledgerId().value())
                .param("from", OffsetDateTime.ofInstant(from, ZoneOffset.UTC))
                .param("to", OffsetDateTime.ofInstant(to, ZoneOffset.UTC))
                .param(
                    "closedAt",
                    OffsetDateTime.ofInstant(closed.closedAt().orElseThrow(), ZoneOffset.UTC))
                .query(Long.class)
                .single())
        .isZero();
    ClosingBalance wallet =
        periods.closingBalances(period.id()).stream()
            .filter(b -> b.accountId().equals(s.wallet()))
            .findFirst()
            .orElseThrow();
    assertThat(wallet.postedCredits()).isEqualTo(posted.get());
    assertThat(s.posted(s.wallet())).isEqualTo(posted.get());
    assertClean();
  }

  @Test
  void closeWaitsForAnUncommittedPostingThatBypassedTheApplication() throws Exception {
    Instant from = Instant.parse("2022-05-01T00:00:00Z");
    AccountingPeriod period =
        periods.open(s.ledgerId(), from, Instant.parse("2022-06-01T00:00:00Z"));
    try (java.sql.Connection raw = connectAsOwner()) {
      raw.setAutoCommit(false);
      RawLedgerSql sql = new RawLedgerSql(raw);
      java.util.UUID txn =
          sql.transaction(
              s.ledgerId().value(),
              "POSTED",
              "STANDARD",
              null,
              OffsetDateTime.parse("2022-05-10T00:00:00Z"));
      OffsetDateTime at = OffsetDateTime.parse("2022-05-10T00:00:00Z");
      sql.entry(
          txn, s.ledgerId().value(), s.cash().value(), "USD", "DEBIT", 42, "POSTED", 1_000, at);
      sql.entry(
          txn, s.ledgerId().value(), s.wallet().value(), "USD", "CREDIT", 42, "POSTED", 1_000, at);

      Future<AccountingPeriod> close =
          pool.submit(() -> periods.close(TestPrincipals.SYSTEM, period.id()));
      Thread.sleep(500);
      assertThat(close.isDone()).as("close must wait for the in-flight posting").isFalse();
      raw.commit();
      close.get(30, TimeUnit.SECONDS);
    }

    assertThat(periods.closingBalances(period.id()))
        .filteredOn(b -> b.accountId().equals(s.wallet()))
        .singleElement()
        .satisfies(b -> assertThat(b.postedCredits()).isEqualTo(42));
  }

  @Test
  void holdsRacingSpendsNeverOverdrawANoNegativeWallet() throws Exception {
    int funds = 100;
    int attempts = 300;
    s.fundWallet(funds);
    List<Callable<Object>> operations = new ArrayList<>();
    for (int i = 0; i < attempts; i++) {
      operations.add(i % 2 == 0 ? () -> s.authorize(1) : () -> s.spendWallet(1));
    }

    List<Object> results = race(operations, LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);

    long succeeded = results.stream().filter(r -> !(r instanceof LedgerErrorCode)).count();
    System.out.printf(
        "holds vs spends: attempts=%d succeeded=%d rejected=%d%n",
        attempts, succeeded, attempts - succeeded);
    assertThat(succeeded).isEqualTo(funds);
    assertThat(s.available(s.wallet())).isZero();
    assertClean();
  }

  @Test
  void concurrentReversalsOfOneTransactionSucceedExactlyOnce() throws Exception {
    for (int trial = 0; trial < REVERSAL_TRIALS; trial++) {
      PostingResult target = s.fundWallet(10);
      List<Callable<Object>> attempts = new ArrayList<>();
      for (int i = 0; i < REVERSAL_THREADS; i++) {
        attempts.add(
            () -> reversals.reverse(TestPrincipals.SYSTEM, target.transactionId(), null, null));
      }

      List<Object> results = race(attempts, LedgerErrorCode.TRANSACTION_ALREADY_REVERSED);

      assertThat(results)
          .filteredOn(LedgerErrorCode.TRANSACTION_ALREADY_REVERSED::equals)
          .hasSize(REVERSAL_THREADS - 1);
    }

    assertThat(s.posted(s.wallet())).isZero();
    assertClean();
  }

  private static Callable<Object> jittered(Callable<Object> operation) {
    return () -> {
      Thread.sleep(ThreadLocalRandom.current().nextInt(0, 4));
      return operation.call();
    };
  }

  /**
   * Starts every operation at once and returns, in order, each result or the expected error code it
   * failed with. Any other failure fails the test.
   */
  private List<Object> race(List<Callable<Object>> operations, LedgerErrorCode expected)
      throws Exception {
    int parallel = Math.min(operations.size(), RACE_THREADS);
    ExecutorService racers = Executors.newFixedThreadPool(parallel);
    try {
      return race(racers, parallel, operations, expected);
    } finally {
      racers.shutdownNow();
    }
  }

  private static List<Object> race(
      ExecutorService racers,
      int parallel,
      List<Callable<Object>> operations,
      LedgerErrorCode expected)
      throws Exception {
    CountDownLatch ready = new CountDownLatch(parallel);
    CountDownLatch go = new CountDownLatch(1);
    List<Future<Object>> futures = new ArrayList<>();
    for (int i = 0; i < operations.size(); i++) {
      Callable<Object> operation = operations.get(i);
      boolean starter = i < parallel;
      futures.add(
          racers.submit(() -> {
            if (starter) {
              ready.countDown();
            }
            go.await();
            try {
              return operation.call();
            } catch (LedgerException e) {
              if (e.code() == expected) {
                return e.code();
              }
              throw e;
            }
          }));
    }
    ready.await();
    go.countDown();
    List<Object> results = new ArrayList<>();
    for (Future<Object> future : futures) {
      results.add(future.get(2, TimeUnit.MINUTES));
    }
    return results;
  }

  private void assertClean() {
    VerificationRun run = verification.run(s.ledgerId(), VerificationRun.Trigger.ON_DEMAND, null);
    assertThat(run.violations()).isEmpty();
  }
}
