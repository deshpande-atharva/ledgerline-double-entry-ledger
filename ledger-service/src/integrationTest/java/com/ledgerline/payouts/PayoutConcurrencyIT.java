package com.ledgerline.payouts;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payouts.application.PayoutAssemblyService.Outcome;
import com.ledgerline.payouts.application.PayoutFileService;
import com.ledgerline.payouts.application.PayoutOutcomeService;
import com.ledgerline.payouts.application.PayoutRun;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.Callable;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Races on payouts against the real database: concurrent assemblies of one merchant and date, and a
 * cancel racing the file that would submit the same payout.
 */
class PayoutConcurrencyIT extends PayoutTestSupport {

  private static final String PO_C = "PO-C";
  private static final int ASSEMBLERS = 8;
  private static final int RACES = 6;

  @Autowired PayoutFileService fileService;
  @Autowired PayoutOutcomeService outcomes;

  private PayoutRun run(UUID ledgerId, LocalDate date) {
    return new PayoutRun(
        LedgerId.of(ledgerId),
        ledgerQueries.currency(CurrencyCode.of("USD")).orElseThrow(),
        date,
        PRINCIPAL);
  }

  private static <T> List<Future<T>> together(ExecutorService pool, List<Callable<T>> tasks) {
    CountDownLatch start = new CountDownLatch(1);
    List<Future<T>> futures = new ArrayList<>();
    for (Callable<T> task : tasks) {
      futures.add(
          pool.submit(() -> {
            start.await(30, TimeUnit.SECONDS);
            return task.call();
          }));
    }
    start.countDown();
    return futures;
  }

  @Test
  void concurrentAssembliesOfOneMerchantAndDateCreateOnePayout() throws Exception {
    Setup s = setUp(PO_C, SIM_A, "USD", 0, "0");
    dailySettings(s.merchantId(), 2, "1.00", "USD");
    UUID capture = captureTransaction(capturedCard(s.merchantId(), "20.00", "USD"));
    settle(PO_C, s.ledgerId(), "USD", List.of(capture));
    PayoutRun run = run(s.ledgerId(), lastBusinessDay());
    TransactionTemplate tx = new TransactionTemplate(transactionManager);

    ExecutorService pool = Executors.newFixedThreadPool(ASSEMBLERS);
    try {
      List<Callable<Outcome>> tasks = new ArrayList<>();
      for (int i = 0; i < ASSEMBLERS; i++) {
        tasks.add(() -> tx.execute(status -> assembly.assemble(run, s.merchantId()).outcome()));
      }
      List<Outcome> results = new ArrayList<>();
      for (Future<Outcome> f : together(pool, tasks)) {
        results.add(f.get(60, TimeUnit.SECONDS));
      }
      assertThat(results).filteredOn(o -> o == Outcome.CREATED).hasSize(1);
      assertThat(results)
          .filteredOn(o -> o != Outcome.CREATED)
          .containsOnly(Outcome.ALREADY_ASSEMBLED);
    } finally {
      pool.shutdownNow();
    }
    assertThat(payouts(s.ledgerId(), "")).hasSize(1);
    assertThat(transactions(s.ledgerId(), "PAYOUT")).isEqualTo(1);
    assertThat(
            count(
                "SELECT count(*) FROM ledger.payout_items WHERE active"
                    + " AND source_transaction_id = ?",
                capture))
        .isEqualTo(1);
    assertThat(postedBalance(inTransit(s))).isEqualTo(2000);
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void aCancelRacingTheFileEitherCancelsThePayoutOrLosesToItsSubmission() throws Exception {
    Setup s = setUp(PO_C, SIM_A, "USD", 0, "0");
    List<UUID> merchants = new ArrayList<>();
    List<UUID> captures = new ArrayList<>();
    for (int i = 0; i < RACES; i++) {
      UUID m = i == 0 ? s.merchantId() : merchant(s.ledgerId(), "PO-C-" + i, "USD");
      dailySettings(m, 2, "1.00", "USD");
      merchants.add(m);
      captures.add(captureTransaction(capturedCard(m, (i + 1) + ".00", "USD")));
    }
    settle(PO_C, s.ledgerId(), "USD", captures);
    TransactionTemplate tx = new TransactionTemplate(transactionManager);

    int canceled = 0;
    int submitted = 0;
    LocalDate date = lastBusinessDay();
    ExecutorService pool = Executors.newFixedThreadPool(2);
    try {
      for (int i = 0; i < RACES; i++) {
        UUID merchant = merchants.get(i);
        PayoutRun run = run(s.ledgerId(), date);
        Outcome assembled = tx.execute(status -> assembly.assemble(run, merchant).outcome());
        assertThat(assembled).isEqualTo(Outcome.CREATED);
        UUID payout =
            UUID.fromString(
                text(
                    "SELECT id::text FROM ledger.payouts WHERE merchant_id = ? AND payout_date = '"
                        + date
                        + "'",
                    merchant));

        List<Future<Object>> raced =
            together(
                pool,
                List.of(
                    () -> attempt(() -> tx.execute(st -> fileService.record(run, 1))),
                    () ->
                        attempt(
                            () -> outcomes.cancel(LedgerId.of(s.ledgerId()), payout, PRINCIPAL))));
        Object file = raced.get(0).get(60, TimeUnit.SECONDS);
        Object cancel = raced.get(1).get(60, TimeUnit.SECONDS);

        String status = text("SELECT status FROM ledger.payouts WHERE id = ?", payout);
        if (status.equals("CANCELED")) {
          canceled++;
          assertThat(file).isEqualTo(PayoutErrorCode.INVALID_PAYOUT_JOB);
          assertThat(cancel).isInstanceOf(PayoutOutcomeService.Outcome.class);
          assertThat(
                  count(
                      "SELECT count(*) FROM ledger.payout_files WHERE payout_date = '"
                          + date
                          + "' AND ledger_id = ?",
                      s.ledgerId()))
              .isZero();
        } else {
          submitted++;
          assertThat(status).isEqualTo("SUBMITTED");
          assertThat(cancel).isEqualTo(PayoutErrorCode.INVALID_PAYOUT_TRANSITION);
          assertThat(
                  text(
                      "SELECT payout_count::text FROM ledger.payout_files WHERE id ="
                          + " (SELECT payout_file_id FROM ledger.payouts WHERE id = ?)",
                      payout))
              .isEqualTo("1");
        }
        date = UTC_CALENDAR.previousBusinessDay(date);
      }
    } finally {
      pool.shutdownNow();
    }
    assertThat(canceled + submitted).isEqualTo(RACES);
    assertThat(transactions(s.ledgerId(), "PAYOUT_REVERSAL")).isEqualTo(canceled);
    assertVerifiesClean(s.ledgerId());
  }

  private static Object attempt(Callable<Object> call) throws Exception {
    try {
      return call.call();
    } catch (PayoutException e) {
      return e.code();
    }
  }
}
