package com.ledgerline.ledger;

import static com.ledgerline.ledger.FxScenario.EUR;
import static com.ledgerline.ledger.FxScenario.JPY;
import static com.ledgerline.ledger.FxScenario.USD;
import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.FxConversionService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import java.util.ArrayList;
import java.util.List;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;

/**
 * FX conversions racing spends and opposite-direction conversions against the real database. The
 * only acceptable failure is an insufficient balance; a deadlock or any other error fails the test.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class FxConcurrencyIT extends SpringIntegrationTest {

  private static final int THREADS = 16;

  @Autowired LedgerSetupService setup;
  @Autowired PostingService posting;
  @Autowired FxConversionService fx;
  @Autowired BalanceService balances;
  @Autowired VerificationService verification;

  private FxScenario s;

  @BeforeEach
  void scenario() {
    s = new FxScenario(setup, posting, fx, balances);
  }

  @Test
  void conversionsRacingSpendsNeverOverdrawTheSourceWallet() throws Exception {
    int funds = 200;
    int attempts = 600;
    s.fund(USD, funds);
    List<Callable<Object>> operations = new ArrayList<>();
    for (int i = 0; i < attempts; i++) {
      operations.add(
          switch (i % 3) {
            case 0 -> () -> s.convert(USD, EUR, 1, "1");
            case 1 -> () -> s.convert(USD, JPY, 1, "100");
            default -> () -> spend(USD, 1);
          });
    }

    long started = System.nanoTime();
    List<Object> results = race(operations);
    long millis = TimeUnit.NANOSECONDS.toMillis(System.nanoTime() - started);

    long succeeded = results.stream().filter(r -> !(r instanceof LedgerErrorCode)).count();
    System.out.printf(
        "fx conversions vs spends: threads=%d attempts=%d succeeded=%d rejected=%d wall=%dms%n",
        THREADS, attempts, succeeded, attempts - succeeded, millis);
    assertThat(succeeded).isEqualTo(funds);
    assertThat(s.available(s.wallet(USD))).isZero();
    assertThat(s.posted(s.wallet(EUR)) + s.posted(s.wallet(JPY)) + spentCount(results))
        .isEqualTo(funds);
    assertClean();
  }

  @Test
  void oppositeDirectionConversionsOverTheSameAccountsDoNotDeadlock() throws Exception {
    s.fund(USD, 100_000);
    s.fund(EUR, 100_000);
    List<Callable<Object>> operations = new ArrayList<>();
    for (int i = 0; i < 400; i++) {
      operations.add(
          i % 2 == 0
              ? () -> s.convert(USD, EUR, 7, "1.0845")
              : () -> s.convert(EUR, USD, 7, "0.9221"));
    }

    List<Object> results = race(operations);

    assertThat(results).noneMatch(LedgerErrorCode.class::isInstance);
    assertThat(balances.trialBalance(s.ledgerId()))
        .allSatisfy((ccy, net) -> assertThat(net).isZero());
    assertClean();
  }

  private long spentCount(List<Object> results) {
    return results.stream().filter(Spent.class::isInstance).count();
  }

  private record Spent() {}

  private Object spend(CurrencyCode currency, long minor) {
    Money amount = Money.of(minor, currency);
    posting.post(
        TestPrincipals.SYSTEM,
        new PostingCommand(
            s.ledgerId(),
            "spend",
            null,
            List.of(
                EntryLine.debit(s.wallet(currency), amount),
                EntryLine.credit(s.cash(currency), amount))));
    return new Spent();
  }

  private List<Object> race(List<Callable<Object>> operations) throws Exception {
    ExecutorService racers = Executors.newFixedThreadPool(THREADS);
    try {
      CountDownLatch go = new CountDownLatch(1);
      List<Future<Object>> futures = new ArrayList<>();
      for (Callable<Object> operation : operations) {
        futures.add(
            racers.submit(() -> {
              go.await();
              try {
                return operation.call();
              } catch (LedgerException e) {
                if (e.code() == LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE) {
                  return e.code();
                }
                throw e;
              }
            }));
      }
      go.countDown();
      List<Object> results = new ArrayList<>();
      for (Future<Object> future : futures) {
        results.add(future.get(2, TimeUnit.MINUTES));
      }
      return results;
    } finally {
      racers.shutdownNow();
    }
  }

  private void assertClean() {
    VerificationRun run = verification.run(s.ledgerId(), VerificationRun.Trigger.ON_DEMAND, null);
    assertThat(run.violations()).isEmpty();
  }
}
