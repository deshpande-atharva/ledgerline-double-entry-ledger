package com.ledgerline.chaos.scenarios;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.chaos.api.HttpJson;
import com.ledgerline.chaos.api.HttpJson.Response;
import com.ledgerline.chaos.api.LedgerlineClient;
import com.ledgerline.chaos.env.ChaosEnvironment;
import com.ledgerline.chaos.env.Toxiproxy;
import com.ledgerline.chaos.oracle.OracleReport;
import com.ledgerline.chaos.workload.Workload;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import org.junit.jupiter.api.Test;

/**
 * SIGKILL of the application at the moments where a crash is most dangerous. After each kill the
 * instance is started again, clients retry with their original idempotency keys, and the oracle
 * must find no lost, duplicated or unbalanced effect.
 */
class ApplicationCrashTest extends ChaosScenario {

  private static final String RUNNING_SETTLEMENT =
      "SELECT coalesce(max(s.commit_count), -1) FROM batch.batch_step_execution s"
          + " JOIN batch.batch_job_execution e ON e.job_execution_id = s.job_execution_id"
          + " JOIN batch.batch_job_instance i ON i.job_instance_id = e.job_instance_id"
          + " WHERE i.job_name = 'settlementAssignmentJob' AND e.status = 'STARTED' AND s.status = 'STARTED'";

  @Test
  void killDuringPostings() {
    long[] restartMs = new long[1];
    FaultRun run =
        runWithFault(
            401,
            8,
            Duration.ofSeconds(5),
            () -> env.kill(ChaosEnvironment.APP_1),
            () -> restartMs[0] = env.restart(ChaosEnvironment.APP_1).toMillis());
    OracleReport report = verifyAndObserve("4a-app-sigkill-during-postings", run);
    report.observe("appRestartToHealthyMs", restartMs[0]);
    assertRecovered(report);
  }

  @Test
  void killBetweenProcessorCallAndRecordingTheOutcome() {
    Workload w = workload(402);
    toxiproxy.latency(Toxiproxy.SIMULATOR_A, "downstream", 2_000, 0);
    toxiproxy.latency(Toxiproxy.SIMULATOR_B, "downstream", 2_000, 0);
    w.callbackDelay(8_000);
    ExecutorService pool = Executors.newFixedThreadPool(12);
    List<CompletableFuture<String>> payments = new ArrayList<>();
    for (int i = 0; i < 12; i++) {
      long s = 4020 + i;
      payments.add(
          CompletableFuture.supplyAsync(
              () -> w.cardPayment(new Random(s), s % 2 == 0 ? "AUTOMATIC" : "MANUAL"), pool));
    }
    String pending =
        "SELECT processor_idempotency_key FROM ledger.payment_attempts WHERE outcome = 'PENDING'";
    awaitTrue(
        "processor calls applied by the processor and not yet recorded",
        () -> w.processedByAProcessor(db.strings(pending)).size() >= 3,
        Duration.ofSeconds(30));
    List<String> inFlight = db.strings(pending);
    env.kill(ChaosEnvironment.APP_1);
    payments.forEach(CompletableFuture::join);
    pool.shutdownNow();
    ChaosEnvironment.sleep(Duration.ofSeconds(3));
    long processed = 0;
    for (String key : inFlight) {
      for (HttpJson sim : simulators.values()) {
        Response r = sim.get("/admin/keys/" + key);
        if (r.ok() && r.path("processed").asLong() > 0) {
          processed++;
        }
      }
    }
    toxiproxy.reset();
    w.callbackDelay(0);
    Duration restart = env.restart(ChaosEnvironment.APP_1);
    w.drain(Duration.ofMinutes(3));
    OracleReport report = verify("4b-app-sigkill-between-processor-call-and-txn-b", List.of(w));
    report.observe("attemptsInFlightAtKill", inFlight.size());
    report.observe("inFlightAttemptsTheProcessorHadApplied", processed);
    report.observe("appRestartToHealthyMs", restart.toMillis());
    report.observe("outcomes", w.summary());
    assertThat(inFlight).as("the kill must land while processor calls are in flight").isNotEmpty();
    assertThat(processed)
        .as("the processor must have applied some in-flight requests")
        .isPositive();
    assertRecovered(report);
  }

  @Test
  void killSettlementJobMidChunk() {
    Workload w = workload(403);
    ExecutorService pool = Executors.newFixedThreadPool(8);
    List<CompletableFuture<String>> payments = new ArrayList<>();
    for (int i = 0; i < 320; i++) {
      long s = 40300 + i;
      payments.add(
          CompletableFuture.supplyAsync(() -> w.cardPayment(new Random(s), "AUTOMATIC"), pool));
    }
    payments.forEach(CompletableFuture::join);
    pool.shutdownNow();
    LocalDate date = w.closeTradeDay();
    toxiproxy.latency(Toxiproxy.POSTGRES, "downstream", 15, 0);
    CompletableFuture<Response> job = CompletableFuture.supplyAsync(() -> w.settle("SIM-A", date));
    awaitTrue(
        "settlement job past its first chunk",
        () -> db.count(RUNNING_SETTLEMENT) >= 1,
        Duration.ofMinutes(4));
    long committedChunks = db.count(RUNNING_SETTLEMENT);
    env.kill(ChaosEnvironment.APP_1);
    Response killed = job.join();
    toxiproxy.reset();
    Duration restart = env.restart(ChaosEnvironment.APP_1);
    Response relaunch = w.settle("SIM-A", date);
    Response again = w.settle("SIM-A", date);
    w.settle("SIM-B", date);
    w.drain(Duration.ofMinutes(2));
    OracleReport report = verify("4c-app-sigkill-settlement-job-mid-chunk", List.of(w));
    report.observe("chunksCommittedAtKill", committedChunks);
    report.observe("launchResponseAtKill", killed.status());
    report.observe(
        "relaunchAfterRestart",
        relaunch.status()
            + " "
            + relaunch.path("status").asString(relaunch.path("code").asString("")));
    report.observe(
        "secondLaunch",
        again.status() + " alreadyComplete=" + again.path("alreadyComplete").asBoolean(false));
    report.observe("appRestartToHealthyMs", restart.toMillis());
    report.observe(
        "settlementItems",
        db.count(
            "SELECT count(*) FROM ledger.settlement_items i JOIN ledger.settlement_batches b ON b.id = i.batch_id WHERE b.ledger_id = '"
                + w.fixture().ledgerId()
                + "'"));
    assertThat(relaunch.status()).as(relaunch.raw()).isIn(200, 201);
    assertThat(relaunch.path("status").asString()).isEqualTo("COMPLETED");
    assertRecovered(report);
  }

  @Test
  void killReconciliationFileJob() {
    Workload w = workload(404);
    ExecutorService pool = Executors.newFixedThreadPool(8);
    List<CompletableFuture<String>> payments = new ArrayList<>();
    for (int i = 0; i < 250; i++) {
      long s = 40400 + i;
      payments.add(
          CompletableFuture.supplyAsync(() -> w.cardPayment(new Random(s), "AUTOMATIC"), pool));
    }
    payments.forEach(CompletableFuture::join);
    pool.shutdownNow();
    LocalDate date = w.closeTradeDay();
    w.settle("SIM-A", date).require(200, 201);
    Response generated =
        simulators
            .get("SIM-A")
            .post(
                "/admin/settlement-reports",
                Map.of(
                    "currency",
                    Workload.CURRENCY,
                    "settlementDate",
                    date.toString(),
                    "seed",
                    404,
                    "rates",
                    Map.of()))
            .require(200);
    byte[] report = generated.path("report").asString().getBytes(StandardCharsets.UTF_8);
    String name = generated.path("reportFileName").asString();
    toxiproxy.latency(Toxiproxy.POSTGRES, "downstream", 15, 0);
    CompletableFuture<Response> upload =
        CompletableFuture.supplyAsync(() ->
            client.upload(w.fixture().ledgerId(), "SETTLEMENT_REPORT", "SIM-A", name, report));
    awaitTrue(
        "inbound file job running",
        () ->
            db.count(
                    "SELECT count(*) FROM batch.batch_job_execution e JOIN batch.batch_job_instance i ON i.job_instance_id = e.job_instance_id"
                        + " WHERE i.job_name = 'inboundFileJob' AND e.status = 'STARTED'")
                > 0,
        Duration.ofMinutes(2));
    ChaosEnvironment.sleep(Duration.ofSeconds(2));
    String fileStatusAtKill =
        String.valueOf(
            db.strings(
                "SELECT status FROM ledger.inbound_files WHERE ledger_id = '"
                    + w.fixture().ledgerId()
                    + "'"));
    env.kill(ChaosEnvironment.APP_1);
    Response atKill = upload.join();
    toxiproxy.reset();
    Duration restart = env.restart(ChaosEnvironment.APP_1);
    Response reupload =
        client.upload(w.fixture().ledgerId(), "SETTLEMENT_REPORT", "SIM-A", name, report);
    String fileId = reupload.path("id").asString();
    Response resumed =
        reupload.path("status").asString().equals("RECONCILED")
            ? reupload
            : client.post(
                "/v1/ledgers/" + w.fixture().ledgerId() + "/inbound-files/" + fileId + "/reconcile",
                null);
    Response finalState =
        client.get("/v1/ledgers/" + w.fixture().ledgerId() + "/inbound-files/" + fileId);
    OracleReport oracleReport = verify("4d-app-sigkill-reconciliation-file-job", List.of(w));
    oracleReport.observe("fileStatusAtKill", fileStatusAtKill);
    oracleReport.observe("uploadResponseAtKill", atKill.status());
    oracleReport.observe(
        "reuploadAfterRestart",
        reupload.status()
            + " "
            + reupload.path("status").asString(reupload.path("code").asString("")));
    oracleReport.observe(
        "reconcileCall",
        resumed.status()
            + " "
            + resumed.path("status").asString(resumed.path("code").asString("")));
    oracleReport.observe("finalFileStatus", finalState.path("status").asString());
    oracleReport.observe("appRestartToHealthyMs", restart.toMillis());
    assertThat(finalState.path("status").asString()).as(finalState.raw()).isEqualTo("RECONCILED");
    assertRecovered(oracleReport);
  }

  @Test
  void killAfterWebhookSentBeforeOutcomeRecorded() {
    Workload w = workload(405);
    toxiproxy.latency(Toxiproxy.RECEIVER, "downstream", 4_000, 0);
    long receivedBefore = receiver.get("/received").require(200).path("requests").asLong();
    w.run(20, 4);
    awaitTrue(
        "receiver has accepted deliveries whose responses are delayed",
        () ->
            receiver.get("/received").path("requests").asLong() > receivedBefore
                && db.count(
                        "SELECT count(*) FROM ledger.webhook_deliveries WHERE status = 'DELIVERING'")
                    > 0,
        Duration.ofSeconds(60));
    long delivering =
        db.count("SELECT count(*) FROM ledger.webhook_deliveries WHERE status = 'DELIVERING'");
    env.kill(ChaosEnvironment.APP_1);
    toxiproxy.reset();
    Duration restart = env.restart(ChaosEnvironment.APP_1);
    w.drain(Duration.ofMinutes(2));
    OracleReport report = verify("4e-app-sigkill-webhook-after-http-success", List.of(w));
    report.observe("deliveriesInFlightAtKill", delivering);
    report.observe("appRestartToHealthyMs", restart.toMillis());
    assertRecovered(report);
  }

  @Test
  void killRelayMidBatch() {
    Workload w = workload(406);
    String unpublished = "SELECT count(*) FROM ledger.outbox_events WHERE published_at IS NULL";
    toxiproxy.enabled(Toxiproxy.KAFKA, false);
    w.run(150, 8);
    long backlogBuilt = db.count(unpublished);
    assertThat(backlogBuilt).as("outbox backlog while the broker is unreachable").isGreaterThan(50);
    toxiproxy.latency(Toxiproxy.KAFKA, "downstream", 1_500, 0);
    toxiproxy.enabled(Toxiproxy.KAFKA, true);
    awaitTrue(
        "relay publishing the backlog",
        () -> db.count(unpublished) < backlogBuilt,
        Duration.ofSeconds(120));
    long backlogAtKill = db.count(unpublished);
    assertThat(backlogAtKill).as("backlog still unpublished at the kill").isPositive();
    env.kill(ChaosEnvironment.APP_1);
    toxiproxy.reset();
    Duration restart = env.restart(ChaosEnvironment.APP_1);
    w.drain(Duration.ofMinutes(2));
    OracleReport report = verify("4f-app-sigkill-outbox-relay-mid-batch", List.of(w));
    report.observe("outboxBacklogAtKill", backlogAtKill);
    report.observe("outboxBacklogBuilt", backlogBuilt);
    report.observe("appRestartToHealthyMs", restart.toMillis());
    assertRecovered(report);
  }

  @Test
  void killDuringApprovalExecution() {
    Workload w = workload(407);
    env.stopGracefully(ChaosEnvironment.APP_1);
    env.restart(ChaosEnvironment.APP_1);
    List<String> tokens = env.awaitTokens(ChaosEnvironment.APP_1, 2);
    LedgerlineClient approver =
        new LedgerlineClient(env.appUrl(ChaosEnvironment.APP_1), tokens.getLast());
    String ledger = w.fixture().ledgerId();
    Map<String, Object> adjustment =
        Map.of(
            "description",
            "chaos adjustment",
            "entries",
            List.of(
                Map.of(
                    "accountId",
                    w.fixture().accounts().get("BANK_CASH"),
                    "direction",
                    "DEBIT",
                    "amount",
                    Workload.money(125)),
                Map.of(
                    "accountId",
                    w.fixture().accounts().get("SUSPENSE"),
                    "direction",
                    "CREDIT",
                    "amount",
                    Workload.money(125))));
    Response proposed =
        client
            .postKeyed(
                "/v1/ledgers/" + ledger + "/approval-requests",
                Map.of(
                    "action",
                    "ADJUSTMENT",
                    "reason",
                    "chaos approval execution",
                    "adjustment",
                    adjustment),
                "chaos-approval-propose-407")
            .require(201);
    String requestId = proposed.path("id").asString();
    toxiproxy.latency(Toxiproxy.POSTGRES, "downstream", 400, 0);
    CompletableFuture<Response> approve =
        CompletableFuture.supplyAsync(() ->
            approver.postKeyed(
                "/v1/approval-requests/" + requestId + "/approve",
                Map.of("note", "ok"),
                "chaos-approval-approve-407"));
    awaitTrue(
        "approval transaction open",
        () ->
            db.count(
                    "SELECT count(*) FROM pg_stat_activity WHERE usename = 'ledgerline_app' AND xact_start IS NOT NULL"
                        + " AND state IN ('active', 'idle in transaction')")
                > 0,
        Duration.ofSeconds(20));
    ChaosEnvironment.sleep(Duration.ofMillis(800));
    env.kill(ChaosEnvironment.APP_1);
    Response atKill = approve.join();
    toxiproxy.reset();
    Duration restart = env.restart(ChaosEnvironment.APP_1);
    String statusAfterRestart =
        db.strings("SELECT status FROM ledger.approval_requests WHERE id = '" + requestId + "'")
            .getFirst();
    Response retried =
        approver.postKeyed(
            "/v1/approval-requests/" + requestId + "/approve",
            Map.of("note", "ok"),
            "chaos-approval-approve-407");
    long adjustments =
        db.count(
            "SELECT count(*) FROM ledger.ledger_transactions WHERE approval_request_id = '"
                + requestId
                + "'");
    OracleReport report = verify("4g-app-sigkill-during-approval-execution", List.of(w));
    report.observe(
        "approveResponseAtKill",
        atKill.status() + (atKill.error() != null ? " " + atKill.error() : ""));
    report.observe("requestStatusAfterRestart", statusAfterRestart);
    report.observe(
        "retriedApprove",
        retried.status()
            + " "
            + retried.path("status").asString(retried.path("code").asString("")));
    report.observe("adjustmentTransactions", adjustments);
    report.observe("appRestartToHealthyMs", restart.toMillis());
    assertThat(retried.path("status").asString()).as(retried.raw()).isEqualTo("EXECUTED");
    assertThat(adjustments).isEqualTo(1);
    assertRecovered(report);
  }
}
