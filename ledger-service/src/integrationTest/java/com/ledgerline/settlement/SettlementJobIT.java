package com.ledgerline.settlement;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.settlement.application.SettlementBatchService;
import com.ledgerline.settlement.application.SettlementJobObserver;
import com.ledgerline.settlement.application.SettlementJobService.JobView;
import com.ledgerline.settlement.application.SettlementRun;
import com.ledgerline.settlement.application.SettlementRunResolver;
import com.ledgerline.settlement.domain.SettlementBatch;
import com.ledgerline.settlement.domain.SettlementErrorCode;
import com.ledgerline.settlement.domain.SettlementException;
import com.ledgerline.verification.VerificationRun;
import io.ledgerline.simulator.SettlementReportGenerator;
import io.ledgerline.simulator.SettlementTermsConfig;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.Statement;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.TestConfiguration;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Import;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.test.context.bean.override.mockito.MockitoSpyBean;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;
import tools.jackson.databind.JsonNode;

/**
 * Settlement jobs over real card payments, with an observer that fails or blocks the job's
 * transactions on request. The integrations {@code STL-A} (USD) and {@code STL-B} (EUR) belong to
 * this class alone.
 */
@Import(SettlementJobIT.ObserverConfiguration.class)
class SettlementJobIT extends SettlementTestSupport {

  @DynamicPropertySource
  static void settlementProperties(DynamicPropertyRegistry registry) {
    registry.add("ledgerline.settlement.chunk-size", () -> "2");
  }

  @TestConfiguration
  static class ObserverConfiguration {
    @Bean
    ControlledObserver controlledSettlementObserver() {
      return new ControlledObserver();
    }
  }

  /** Fails or blocks the settlement job's transactions on request. */
  static final class ControlledObserver implements SettlementJobObserver {
    final AtomicInteger written = new AtomicInteger();
    final AtomicInteger failWhenWrittenReaches = new AtomicInteger(-1);
    final AtomicBoolean failBeforeCloseCommit = new AtomicBoolean();
    volatile CountDownLatch entered;
    volatile CountDownLatch release;
    volatile CountDownLatch closeEntered;
    volatile CountDownLatch closeRelease;

    void reset() {
      written.set(0);
      failWhenWrittenReaches.set(-1);
      failBeforeCloseCommit.set(false);
      entered = null;
      release = null;
      closeEntered = null;
      closeRelease = null;
    }

    @Override
    public void itemsWritten(SettlementRun run, int inserted) {
      int total = written.addAndGet(inserted);
      CountDownLatch e = entered;
      if (e != null) {
        e.countDown();
        try {
          release.await(30, TimeUnit.SECONDS);
        } catch (InterruptedException ex) {
          Thread.currentThread().interrupt();
        }
      }
      int threshold = failWhenWrittenReaches.get();
      if (threshold >= 0 && total >= threshold) {
        failWhenWrittenReaches.set(-1);
        throw new IllegalStateException("injected failure after " + total + " items written");
      }
    }

    @Override
    public void beforeCloseCommit(SettlementBatch batch) {
      if (failBeforeCloseCommit.getAndSet(false)) {
        throw new IllegalStateException("injected failure before the close commits");
      }
      CountDownLatch e = closeEntered;
      if (e != null) {
        closeEntered = null;
        e.countDown();
        try {
          closeRelease.await(30, TimeUnit.SECONDS);
        } catch (InterruptedException ex) {
          Thread.currentThread().interrupt();
        }
      }
    }
  }

  @Autowired ControlledObserver observer;
  @Autowired SettlementBatchService batchService;
  @Autowired SettlementRunResolver runResolver;
  @Autowired PlatformTransactionManager transactionManager;
  @MockitoSpyBean java.time.Clock clock;

  @BeforeEach
  void resetObserver() {
    observer.reset();
  }

  @Test
  void aCalendarZoneThatTheDatabaseDoesNotListIsRejectedAsInvalidNotAsAnInternalError() {
    Response offset =
        post("/v1/business-calendars", admin, "{\"code\":\"OFFSET-ZONE\",\"timeZone\":\"+06:00\"}");
    Response region =
        post("/v1/business-calendars", admin, "{\"code\":\"GMT-ZONE\",\"timeZone\":\"Etc/GMT-6\"}");

    assertThat(offset.status()).as(offset.text()).isEqualTo(422);
    assertThat(offset.json().path("code").asString()).isEqualTo("INVALID_CALENDAR");
    assertThat(region.status()).as(region.text()).isIn(201, 409);
  }

  @Test
  void capturesAndRefundsOfOneDaySettleInOneBatchAndThePostingClearsTheReceivable() {
    Setup s = setUp(STL_A, SIM_A, "USD", 250, "0.10");
    UUID first = capturedCard(s, "100.00", "USD");
    UUID second = capturedCard(s, "50.00", "USD");
    UUID third = capturedCard(s, "20.01", "USD");
    UUID refund = refunded(first, "30.00", "USD");
    Response funded =
        postTransaction(
            s.ledgerId(),
            admin,
            UUID.randomUUID().toString(),
            transfer(s.bankCash(), s.wallet(), "50.00", "USD"));
    assertThat(funded.status()).as(funded.text()).isEqualTo(201);
    Response wallet =
        createPayment(
            UUID.randomUUID().toString(),
            walletPayment(s.merchantId(), "5.00", s.wallet(), "AUTOMATIC"));
    assertThat(wallet.json().path("status").asString()).isEqualTo("CAPTURED");
    Response declined =
        createPayment(
            UUID.randomUUID().toString(),
            cardPayment(s.merchantId(), "9.00", "tok_sim_authorize_decline", "AUTOMATIC"));
    assertThat(declined.json().path("status").asString()).isEqualTo("DECLINED");
    LocalDate date =
        settlementDateOf(
            List.of(
                captureTransaction(first),
                captureTransaction(second),
                captureTransaction(third),
                refundTransaction(refund)));

    JobView job = launch(STL_A, s.ledgerId(), USD, date);

    assertThat(job.status()).isEqualTo("COMPLETED");
    assertThat(job.alreadyComplete()).isFalse();
    JsonNode batch = onlyBatch(s.ledgerId());
    assertThat(batch.path("status").asString()).isEqualTo("CLOSED");
    assertThat(batch.path("settlementDate").asString()).isEqualTo(date.toString());
    assertThat(batch.path("itemCount").asInt()).isEqualTo(4);
    assertThat(batch.path("gross").path("amount").asString()).isEqualTo("140.01");
    assertThat(batch.path("processorFee").path("amount").asString()).isEqualTo("4.55");
    assertThat(batch.path("net").path("amount").asString()).isEqualTo("135.46");
    List<String> items = new ArrayList<>();
    batch
        .path("items")
        .forEach(i ->
            items.add(
                i.path("kind").asString()
                    + " "
                    + i.path("gross").path("amount").asString()
                    + " "
                    + i.path("processorFee").path("amount").asString()
                    + " "
                    + i.path("late").asBoolean()));
    assertThat(items)
        .containsExactlyInAnyOrder(
            "CAPTURE 100.00 2.60 false",
            "CAPTURE 50.00 1.35 false",
            "CAPTURE 20.01 0.60 false",
            "REFUND -30.00 0.00 false");
    UUID transaction = UUID.fromString(batch.path("settlementTransactionId").asString());
    assertThat(
            rows(
                "SELECT account_id || ' ' || direction || ' ' || amount_minor FROM ledger.entries WHERE transaction_id = ?",
                transaction))
        .containsExactlyInAnyOrder(
            s.receivable() + " CREDIT 14001",
            s.clearing() + " DEBIT 13546",
            s.feeExpense() + " DEBIT 455");
    assertThat(postedBalance(s.receivable())).isZero();
    assertThat(postedBalance(s.clearing())).isEqualTo(13_546);
    assertThat(postedBalance(s.feeExpense())).isEqualTo(455);
    assertThat(closedEvents(UUID.fromString(batch.path("id").asString()))).isEqualTo(1);
    assertVerifiesClean(s.ledgerId());

    SettlementTermsConfig simulatorTerms =
        new SettlementTermsConfig("USD", ZoneOffset.UTC, Set.of(), CUTOFF, 0, 250, 10, false);
    String report =
        new SettlementReportGenerator()
            .generate(SIM_A.engine().settledOperations(), simulatorTerms, date, "X", 1, Map.of())
            .csv();
    List<String> reported =
        Arrays.stream(report.split("\n"))
            .filter(line -> line.startsWith("D,"))
            .map(line -> line.split(","))
            .map(r -> r[5] + " " + r[6] + " " + r[7] + " " + r[8])
            .toList();
    List<String> settled =
        rows(
                "SELECT p.processor_reference, i.kind, i.gross_minor, i.processor_fee_minor"
                    + " FROM ledger.settlement_items i"
                    + " LEFT JOIN ledger.payment_refunds r ON r.id = i.refund_id"
                    + " JOIN ledger.payment_intents p ON p.id = coalesce(i.payment_id, r.payment_id)"
                    + " WHERE i.batch_id = ?",
                UUID.fromString(batch.path("id").asString()))
            .stream()
            .map(r -> r.replace('|', ' '))
            .toList();
    assertThat(reported).containsExactlyInAnyOrderElementsOf(settled);
  }

  @Test
  void aCompletedBatchIsNotRunAgainAndLaterItemsSettleLateInTheNextBatch() {
    Setup s = setUp(STL_A, SIM_A, "USD", 250, "0.10");
    UUID payment = capturedCard(s, "40.00", "USD");
    LocalDate date = settlementDateOf(List.of(captureTransaction(payment)));
    JobView first = launch(STL_A, s.ledgerId(), USD, date);
    assertThat(first.status()).isEqualTo("COMPLETED");

    JobView again = launch(STL_A, s.ledgerId(), USD, date);

    assertThat(again.alreadyComplete()).isTrue();
    assertThat(again.executionId()).isEqualTo(first.executionId());
    assertThat(settlementTransactions(s.ledgerId())).isEqualTo(1);

    UUID refund = refunded(payment, "40.00", "USD");
    assertThat(settlementDateOf(List.of(refundTransaction(refund)))).isEqualTo(date);
    LocalDate next = UTC_CALENDAR.nextBusinessDay(date);
    JobView late = launch(STL_A, s.ledgerId(), USD, next);

    assertThat(late.status()).isEqualTo("COMPLETED");
    JsonNode batch = batchOn(s.ledgerId(), next);
    assertThat(batch.path("itemCount").asInt()).isEqualTo(1);
    assertThat(batch.path("items").get(0).path("late").asBoolean()).isTrue();
    assertThat(batch.path("gross").path("amount").asString()).isEqualTo("-40.00");
    assertThat(batch.path("net").path("amount").asString()).isEqualTo("-40.00");
    UUID transaction = UUID.fromString(batch.path("settlementTransactionId").asString());
    assertThat(
            rows(
                "SELECT account_id || ' ' || direction || ' ' || amount_minor FROM ledger.entries WHERE transaction_id = ?",
                transaction))
        .containsExactlyInAnyOrder(s.receivable() + " DEBIT 4000", s.clearing() + " CREDIT 4000");
    assertThat(postedBalance(s.receivable())).isZero();
    assertThat(postedBalance(s.clearing())).isEqualTo(3_890 - 4_000);
    assertThat(settlementTransactions(s.ledgerId())).isEqualTo(2);
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void aJobThatFailsMidChunkResumesOnRestartWithoutAssigningAnythingTwice() {
    Setup s = setUp(STL_A, SIM_A, "USD", 0, "0");
    List<UUID> transactions = new ArrayList<>();
    for (int i = 1; i <= 5; i++) {
      transactions.add(captureTransaction(capturedCard(s, i + ".00", "USD")));
    }
    LocalDate date = settlementDateOf(transactions);
    observer.failWhenWrittenReaches.set(4);

    JobView failed = launch(STL_A, s.ledgerId(), USD, date);

    assertThat(failed.status()).isEqualTo("FAILED");
    UUID batchId = UUID.fromString(onlyBatch(s.ledgerId()).path("id").asString());
    assertThat(count("SELECT count(*) FROM ledger.settlement_items WHERE batch_id = ?", batchId))
        .isEqualTo(2);
    assertThat(batch(batchId).path("status").asString()).isEqualTo("OPEN");

    JobView restarted = settlementJobs.restart(failed.executionId());

    assertThat(restarted.status()).isEqualTo("COMPLETED");
    assertThat(restarted.instanceId()).isEqualTo(failed.instanceId());
    JsonNode batch = batch(batchId);
    assertThat(batch.path("status").asString()).isEqualTo("CLOSED");
    assertThat(batch.path("itemCount").asInt()).isEqualTo(5);
    assertThat(batch.path("gross").path("amount").asString()).isEqualTo("15.00");
    assertThat(
            count(
                "SELECT count(DISTINCT source_transaction_id) FROM ledger.settlement_items WHERE batch_id = ?",
                batchId))
        .isEqualTo(5);
    assertThat(settlementTransactions(s.ledgerId())).isEqualTo(1);
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void aJobLeftRunningByAProcessThatDiedIsResumedByTheNextLaunch() throws Exception {
    Setup s = setUp(STL_A, SIM_A, "USD", 0, "0");
    List<UUID> transactions = new ArrayList<>();
    for (int i = 1; i <= 5; i++) {
      transactions.add(captureTransaction(capturedCard(s, i + ".00", "USD")));
    }
    LocalDate date = settlementDateOf(transactions);
    observer.failWhenWrittenReaches.set(4);
    JobView interrupted = launch(STL_A, s.ledgerId(), USD, date);
    leaveAsAKilledProcessWould(interrupted.executionId());
    assertThat(settlementJobs.status(interrupted.executionId()).status()).isEqualTo("STARTED");

    JobView resumed = launch(STL_A, s.ledgerId(), USD, date);

    assertThat(resumed.status()).isEqualTo("COMPLETED");
    assertThat(resumed.instanceId()).isEqualTo(interrupted.instanceId());
    assertThat(settlementJobs.status(interrupted.executionId()).status()).isEqualTo("FAILED");
    UUID batchId = UUID.fromString(onlyBatch(s.ledgerId()).path("id").asString());
    JsonNode batch = batch(batchId);
    assertThat(batch.path("status").asString()).isEqualTo("CLOSED");
    assertThat(batch.path("itemCount").asInt()).isEqualTo(5);
    assertThat(
            count(
                "SELECT count(DISTINCT source_transaction_id) FROM ledger.settlement_items WHERE batch_id = ?",
                batchId))
        .isEqualTo(5);
    assertThat(settlementTransactions(s.ledgerId())).isEqualTo(1);
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void anExecutionLeftRunningByAProcessThatDiedCanBeRestartedByItsId() throws Exception {
    Setup s = setUp(STL_A, SIM_A, "USD", 0, "0");
    List<UUID> transactions = new ArrayList<>();
    for (int i = 1; i <= 3; i++) {
      transactions.add(captureTransaction(capturedCard(s, i + ".00", "USD")));
    }
    LocalDate date = settlementDateOf(transactions);
    observer.failWhenWrittenReaches.set(2);
    JobView interrupted = launch(STL_A, s.ledgerId(), USD, date);
    leaveAsAKilledProcessWould(interrupted.executionId());

    JobView restarted = settlementJobs.restart(interrupted.executionId());

    assertThat(restarted.status()).isEqualTo("COMPLETED");
    assertThat(restarted.instanceId()).isEqualTo(interrupted.instanceId());
    assertThat(
            batch(UUID.fromString(onlyBatch(s.ledgerId()).path("id").asString()))
                .path("itemCount")
                .asInt())
        .isEqualTo(3);
    assertThat(settlementTransactions(s.ledgerId())).isEqualTo(1);
    assertVerifiesClean(s.ledgerId());
  }

  private static void leaveAsAKilledProcessWould(long executionId) throws Exception {
    try (Connection c = connectAsOwner();
        PreparedStatement job =
            c.prepareStatement(
                "UPDATE batch.batch_job_execution SET status = 'STARTED', exit_code = 'UNKNOWN',"
                    + " exit_message = '', end_time = NULL WHERE job_execution_id = ?");
        PreparedStatement steps =
            c.prepareStatement(
                "UPDATE batch.batch_step_execution SET status = 'STARTED', exit_code = 'EXECUTING',"
                    + " exit_message = '', end_time = NULL"
                    + " WHERE job_execution_id = ? AND status = 'FAILED'")) {
      job.setLong(1, executionId);
      assertThat(job.executeUpdate()).isEqualTo(1);
      steps.setLong(1, executionId);
      assertThat(steps.executeUpdate()).isEqualTo(1);
    }
  }

  @Test
  void aSecondCloseOfTheSameBatchWaitsForTheFirstAndFindsItClosed() throws Exception {
    Setup s = setUp(STL_A, SIM_A, "USD", 100, "0");
    LocalDate date = settlementDateOf(List.of(captureTransaction(capturedCard(s, "15.00", "USD"))));
    observer.failBeforeCloseCommit.set(true);
    assertThat(launch(STL_A, s.ledgerId(), USD, date).status()).isEqualTo("FAILED");
    UUID batchId = UUID.fromString(onlyBatch(s.ledgerId()).path("id").asString());
    SettlementRun run = runResolver.resolve(STL_A, LedgerId.of(s.ledgerId()), USD, date, PRINCIPAL);
    TransactionTemplate transaction = new TransactionTemplate(transactionManager);
    observer.closeEntered = new CountDownLatch(1);
    observer.closeRelease = new CountDownLatch(1);
    CountDownLatch firstPaused = observer.closeEntered;

    CompletableFuture<Optional<SettlementBatch>> first =
        CompletableFuture.supplyAsync(() -> transaction.execute(status -> batchService.close(run)));
    assertThat(firstPaused.await(30, TimeUnit.SECONDS)).isTrue();
    CompletableFuture<Optional<SettlementBatch>> second =
        CompletableFuture.supplyAsync(() -> transaction.execute(status -> batchService.close(run)));
    awaitLockWaiter(Duration.ofSeconds(20));
    observer.closeRelease.countDown();

    Optional<SettlementBatch> firstClosed = first.get(60, TimeUnit.SECONDS);
    Optional<SettlementBatch> secondClosed = second.get(60, TimeUnit.SECONDS);
    assertThat(firstClosed).isPresent();
    assertThat(secondClosed).isPresent();
    assertThat(secondClosed.get().settlementTransactionId())
        .isEqualTo(firstClosed.get().settlementTransactionId());
    assertThat(batch(batchId).path("status").asString()).isEqualTo("CLOSED");
    assertThat(settlementTransactions(s.ledgerId())).isEqualTo(1);
    assertThat(closedEvents(batchId)).isEqualTo(1);
    assertVerifiesClean(s.ledgerId());
  }

  private static void awaitLockWaiter(Duration timeout) throws Exception {
    long deadline = System.nanoTime() + timeout.toNanos();
    try (Connection c = connectAsOwner();
        Statement statement = c.createStatement()) {
      while (System.nanoTime() < deadline) {
        try (ResultSet rs =
            statement.executeQuery(
                "SELECT count(*) FROM pg_locks WHERE NOT granted"
                    + " AND locktype IN ('transactionid', 'tuple')")) {
          rs.next();
          if (rs.getLong(1) > 0) {
            return;
          }
        }
        Thread.sleep(50);
      }
    }
    throw new AssertionError("the second close never waited for a lock");
  }

  @Test
  void aFailureBeforeTheCloseCommitsLeavesTheBatchOpenAndTheRestartPostsOnce() {
    Setup s = setUp(STL_A, SIM_A, "USD", 100, "0");
    LocalDate date = settlementDateOf(List.of(captureTransaction(capturedCard(s, "12.00", "USD"))));
    observer.failBeforeCloseCommit.set(true);

    JobView failed = launch(STL_A, s.ledgerId(), USD, date);

    assertThat(failed.status()).isEqualTo("FAILED");
    JsonNode open = onlyBatch(s.ledgerId());
    UUID batchId = UUID.fromString(open.path("id").asString());
    assertThat(open.path("status").asString()).isEqualTo("OPEN");
    assertThat(settlementTransactions(s.ledgerId())).isZero();
    assertThat(closedEvents(batchId)).isZero();

    JobView restarted = settlementJobs.restart(failed.executionId());

    assertThat(restarted.status()).isEqualTo("COMPLETED");
    assertThat(batch(batchId).path("status").asString()).isEqualTo("CLOSED");
    assertThat(settlementTransactions(s.ledgerId())).isEqualTo(1);
    assertThat(closedEvents(batchId)).isEqualTo(1);
    assertThatThrownBy(() -> settlementJobs.restart(restarted.executionId()))
        .isInstanceOfSatisfying(
            SettlementException.class,
            e ->
                assertThat(e.code()).isEqualTo(SettlementErrorCode.SETTLEMENT_JOB_NOT_RESTARTABLE));
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void aSecondLaunchWhileTheBatchsJobRunsIsRejectedAndTheJobRunsOnce() throws Exception {
    Setup s = setUp(STL_A, SIM_A, "USD", 0, "0");
    LocalDate date = settlementDateOf(List.of(captureTransaction(capturedCard(s, "3.00", "USD"))));
    observer.entered = new CountDownLatch(1);
    observer.release = new CountDownLatch(1);

    CompletableFuture<JobView> running =
        CompletableFuture.supplyAsync(() -> launch(STL_A, s.ledgerId(), USD, date));
    assertThat(observer.entered.await(30, TimeUnit.SECONDS)).isTrue();
    try {
      assertThatThrownBy(() -> launch(STL_A, s.ledgerId(), USD, date))
          .isInstanceOfSatisfying(
              SettlementException.class,
              e -> assertThat(e.code()).isEqualTo(SettlementErrorCode.SETTLEMENT_JOB_RUNNING));
    } finally {
      observer.release.countDown();
    }

    assertThat(running.get(60, TimeUnit.SECONDS).status()).isEqualTo("COMPLETED");
    assertThat(settlementJobs.executions(STL_A, LedgerId.of(s.ledgerId()), USD, date)).hasSize(1);
    assertThat(settlementTransactions(s.ledgerId())).isEqualTo(1);
  }

  @Test
  void batchesAreKeptApartByIntegrationLedgerAndCurrencyAndAZeroBatchPostsNothing() {
    Setup usd = setUp(STL_A, SIM_A, "USD", 0, "0.05");
    Setup eur = setUp(STL_B, SIM_B, "EUR", 0, "0");
    UUID usdPayment = capturedCard(usd, "7.00", "USD");
    UUID eurPayment = capturedCard(eur, "10.00", "EUR");
    UUID eurRefund = refunded(eurPayment, "10.00", "EUR");
    LocalDate date =
        settlementDateOf(
            List.of(
                captureTransaction(usdPayment),
                captureTransaction(eurPayment),
                refundTransaction(eurRefund)));

    assertThat(launch(STL_A, usd.ledgerId(), USD, date).status()).isEqualTo("COMPLETED");
    assertThat(launch(STL_B, eur.ledgerId(), EUR, date).status()).isEqualTo("COMPLETED");

    JsonNode usdBatch = onlyBatch(usd.ledgerId());
    assertThat(usdBatch.path("integration").asString()).isEqualTo(STL_A);
    assertThat(usdBatch.path("itemCount").asInt()).isEqualTo(1);
    assertThat(usdBatch.path("net").path("amount").asString()).isEqualTo("6.95");
    JsonNode eurBatch = onlyBatch(eur.ledgerId());
    assertThat(eurBatch.path("integration").asString()).isEqualTo(STL_B);
    assertThat(eurBatch.path("currency").asString()).isEqualTo("EUR");
    assertThat(eurBatch.path("itemCount").asInt()).isEqualTo(2);
    assertThat(eurBatch.path("gross").path("amount").asString()).isEqualTo("0.00");
    assertThat(eurBatch.path("status").asString()).isEqualTo("CLOSED");
    assertThat(eurBatch.path("settlementTransactionId").isNull()).isTrue();
    assertThat(settlementTransactions(eur.ledgerId())).isZero();
    assertThat(closedEvents(UUID.fromString(eurBatch.path("id").asString()))).isEqualTo(1);
    assertThatThrownBy(() -> launch(STL_A, eur.ledgerId(), EUR, date))
        .isInstanceOfSatisfying(
            SettlementException.class,
            e -> assertThat(e.code()).isEqualTo(SettlementErrorCode.PROCESSOR_NOT_FOUND));
    assertVerifiesClean(usd.ledgerId());
    assertVerifiesClean(eur.ledgerId());
  }

  @Test
  void theApiRefusesABatchBeforeItsCutoffAndRunsAndReportsOneAfterIt() {
    Setup s = setUp(STL_A, SIM_A, "USD", 0, "0");
    LocalDate date = settlementDateOf(List.of(captureTransaction(capturedCard(s, "1.00", "USD"))));
    String body =
        "{\"integration\":\"%s\",\"ledgerId\":\"%s\",\"currency\":\"USD\",\"settlementDate\":\"%s\"}";

    Response early = post("/v1/settlement-jobs", admin, body.formatted(STL_A, s.ledgerId(), date));
    assertThat(early.status()).as(early.text()).isEqualTo(422);
    assertThat(early.code()).isEqualTo("INVALID_SETTLEMENT_JOB");

    LocalDate past = UTC_CALENDAR.previousBusinessDay(date.minusDays(7));
    Response ran = post("/v1/settlement-jobs", admin, body.formatted(STL_A, s.ledgerId(), past));
    assertThat(ran.status()).as(ran.text()).isEqualTo(201);
    assertThat(ran.json().path("status").asString()).isEqualTo("COMPLETED");
    assertThat(ran.json().path("steps")).hasSize(2);
    long executionId = ran.json().path("executionId").asLong();
    assertThat(ran.headers().getLocation()).hasPath("/v1/settlement-jobs/" + executionId);
    Response replay = post("/v1/settlement-jobs", admin, body.formatted(STL_A, s.ledgerId(), past));
    assertThat(replay.status()).isEqualTo(200);
    assertThat(replay.json().path("alreadyComplete").asBoolean()).isTrue();
    assertThat(
            get("/v1/settlement-jobs/" + executionId, admin)
                .json()
                .path("settlementDate")
                .asString())
        .isEqualTo(past.toString());
    JsonNode batches =
        get("/v1/ledgers/" + s.ledgerId() + "/settlement-batches", admin).json().path("batches");
    assertThat(batches.isArray()).isTrue();
    assertThat(batches).isEmpty();
    assertThat(get("/v1/settlement-jobs/999999999", admin).status()).isEqualTo(404);

    String readOnly = issueKey(com.ledgerline.security.Scope.LEDGER_READ);
    assertThat(
            post("/v1/settlement-jobs", readOnly, body.formatted(STL_A, s.ledgerId(), past))
                .status())
        .isEqualTo(403);
    Response unknown =
        post("/v1/settlement-jobs", admin, body.formatted("STL-NONE", s.ledgerId(), past));
    assertThat(unknown.status()).isEqualTo(404);
    assertThat(unknown.code()).isEqualTo("INTEGRATION_NOT_FOUND");
  }

  @Test
  void itemsLeftUnassignedPastTheThresholdAreAHighReviewItemUntilTheySettle() {
    Setup s = setUp(STL_A, SIM_A, "USD", 0, "0");
    UUID payment = capturedCard(s, "8.00", "USD");
    LocalDate date = settlementDateOf(List.of(captureTransaction(payment)));
    assertThat(overdueWarnings(s.ledgerId())).isEmpty();

    Instant later = Instant.now().plus(java.time.Duration.ofDays(10));
    org.mockito.Mockito.doReturn(later).when(clock).instant();
    try {
      assertThat(overdueWarnings(s.ledgerId()))
          .singleElement()
          .satisfies(w -> {
            assertThat(w.detail())
                .containsEntry("reason", "UNASSIGNED_PAST_SETTLEMENT_DATE")
                .containsEntry("items", "1");
          });
    } finally {
      org.mockito.Mockito.reset(clock);
    }

    assertThat(launch(STL_A, s.ledgerId(), USD, date).status()).isEqualTo("COMPLETED");
    org.mockito.Mockito.doReturn(later).when(clock).instant();
    try {
      assertThat(overdueWarnings(s.ledgerId())).isEmpty();
    } finally {
      org.mockito.Mockito.reset(clock);
    }
  }

  private List<com.ledgerline.verification.Warning> overdueWarnings(UUID ledgerId) {
    return verification
        .run(LedgerId.of(ledgerId), VerificationRun.Trigger.ON_DEMAND, null)
        .warnings()
        .stream()
        .filter(w -> w.check().equals("settlement_items_overdue"))
        .toList();
  }
}
