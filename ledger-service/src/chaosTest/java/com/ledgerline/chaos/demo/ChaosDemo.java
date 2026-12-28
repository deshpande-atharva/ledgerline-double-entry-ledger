package com.ledgerline.chaos.demo;

import com.ledgerline.chaos.api.HttpJson;
import com.ledgerline.chaos.api.LedgerlineClient;
import com.ledgerline.chaos.env.ChaosDatabase;
import com.ledgerline.chaos.env.ChaosEnvironment;
import com.ledgerline.chaos.env.Toxiproxy;
import com.ledgerline.chaos.oracle.CorrectnessOracle;
import com.ledgerline.chaos.oracle.OracleReport;
import com.ledgerline.chaos.workload.Operation;
import com.ledgerline.chaos.workload.Workload;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * A narrated failure demo. Starts the fault-injection topology, drives mixed traffic through three
 * faults in turn (a processor that stops answering, a SIGKILL of the ledger service while processor
 * calls are in flight, a Kafka broker crash), runs a settlement and reconciliation cycle, then runs
 * the correctness oracle and prints a summary. Pass {@code --keep} to leave the topology running.
 */
public final class ChaosDemo {

  private final List<String> faults = new ArrayList<>();
  private ChaosEnvironment env;
  private ChaosDatabase db;
  private Toxiproxy toxiproxy;

  private ChaosDemo() {}

  public static void main(String[] args) {
    boolean keep = List.of(args).contains("--keep");
    boolean passed = new ChaosDemo().run(keep);
    System.exit(passed ? 0 : 1);
  }

  private boolean run(boolean keep) {
    say("Checking Docker resources");
    ChaosEnvironment.checkResources();
    say(
        "Starting the topology: PostgreSQL, Kafka, Schema Registry, Toxiproxy, two processor"
            + " simulators, a webhook receiver and the ledger service (the first run builds the"
            + " images)");
    env = ChaosEnvironment.shared();
    db = new ChaosDatabase(env);
    toxiproxy = new Toxiproxy(env.toxiproxyUrl());
    try {
      return demo();
    } finally {
      toxiproxy.reset();
      if (keep) {
        say(
            "Topology left running (Compose project "
                + ChaosEnvironment.PROJECT
                + "); ledger service on "
                + env.appUrl(ChaosEnvironment.APP_1));
      } else {
        say("Removing the topology and its volumes");
        env.destroy();
      }
    }
  }

  private boolean demo() {
    LedgerlineClient client =
        new LedgerlineClient(
            env.appUrl(ChaosEnvironment.APP_1),
            env.awaitTokens(ChaosEnvironment.APP_1, 1).getFirst());
    Map<String, HttpJson> simulators =
        Map.of(
            "SIM-A",
            new HttpJson(
                env.simulatorAdminUrl(ChaosEnvironment.SIMULATOR_A), Duration.ofSeconds(30)),
            "SIM-B",
            new HttpJson(
                env.simulatorAdminUrl(ChaosEnvironment.SIMULATOR_B), Duration.ofSeconds(30)));
    HttpJson receiver = new HttpJson(env.receiverUrl(), Duration.ofSeconds(10));
    CorrectnessOracle oracle = new CorrectnessOracle(env, db, client, simulators, receiver);

    Workload w = new Workload(client, simulators, env.callbackSecret(), 2026);
    w.setUp();
    String ledger = w.fixture().ledgerId();
    say("Ledger " + ledger + " created with two processors, a merchant and a webhook endpoint");
    say("Warm-up: 40 mixed operations (postings, card and wallet payments, refunds, FX, holds)");
    w.run(40, 4);

    processorBlackHole(w);
    killDuringPayments(w);
    brokerCrash(w);

    say("Re-sending every operation still without a definite answer, with its original key");
    int unresolved = w.drain(Duration.ofMinutes(3)).size();
    say("Operations still unresolved: " + unresolved);

    say("Closing the trade day, then settlement, reports, payouts and bank files");
    Workload.CycleResult cycle = w.settlementCycle();
    say(
        "Settlement date "
            + cycle.settlementDate()
            + ", settlement jobs (HTTP status) "
            + cycle.settlementJobStatus()
            + (cycle.notes().isEmpty() ? "" : ", notes " + cycle.notes()));

    say(
        "Correctness oracle: waits for quiescence, then cross-checks ledger, processors, Kafka,"
            + " projection and webhooks");
    OracleReport report = oracle.verify("demo", List.of(w), Duration.ofMinutes(6));
    summary(w, ledger, report, unresolved);
    return report.passed();
  }

  private void processorBlackHole(Workload w) {
    fault(
        "Fault 1: processor SIM-A stops answering (requests arrive, responses never return), 20 s");
    toxiproxy.add(
        Toxiproxy.SIMULATOR_A, "black-hole", "timeout", "downstream", Map.of("timeout", 0));
    Instant until = Instant.now().plusSeconds(20);
    int done = w.runUntil(() -> Instant.now().isAfter(until), 4);
    toxiproxy.reset();
    say(done + " operations ran during the fault; SIM-A answers again");
    say("Waiting 12 s for the processor circuit breakers to let calls through again");
    ChaosEnvironment.sleep(Duration.ofSeconds(12));
  }

  private void killDuringPayments(Workload w) {
    fault("Fault 2: SIGKILL of the ledger service between processor call and recording the result");
    toxiproxy.latency(Toxiproxy.SIMULATOR_A, "downstream", 2_000, 0);
    toxiproxy.latency(Toxiproxy.SIMULATOR_B, "downstream", 2_000, 0);
    w.callbackDelay(8_000);
    ExecutorService pool = Executors.newFixedThreadPool(10);
    List<CompletableFuture<String>> payments = new ArrayList<>();
    Instant deadline = Instant.now().plusSeconds(60);
    long inFlight = 0;
    int started = 0;
    int before = w.operations().size();
    while (Instant.now().isBefore(deadline) && inFlight < 3) {
      long seed = 9000 + started++;
      payments.add(
          CompletableFuture.supplyAsync(() -> w.cardPayment(new Random(seed), "AUTOMATIC"), pool));
      ChaosEnvironment.sleep(Duration.ofMillis(300));
      inFlight =
          w.processedByAProcessor(
                  db.strings(
                      "SELECT processor_idempotency_key FROM ledger.payment_attempts"
                          + " WHERE outcome = 'PENDING'"))
              .size();
    }
    if (inFlight == 0) {
      pool.shutdownNow();
      List<Operation> ops = w.operations();
      throw new IllegalStateException(
          "no processor request was in flight after 60 s; the kill could not be placed; "
              + started
              + " payments started; attempts by outcome "
              + db.query(
                  "SELECT outcome, count(*) AS n FROM ledger.payment_attempts GROUP BY outcome")
              + "; first operations of this fault "
              + ops.subList(before, Math.min(ops.size(), before + 4)));
    }
    say(
        inFlight
            + " processor requests applied by the processor and not yet recorded by the ledger ("
            + started
            + " payments started); killing now");
    env.kill(ChaosEnvironment.APP_1);
    payments.forEach(CompletableFuture::join);
    pool.shutdownNow();
    toxiproxy.reset();
    w.callbackDelay(0);
    Duration restart = env.restart(ChaosEnvironment.APP_1);
    say("Ledger service restarted and healthy after " + restart.toMillis() + " ms");
  }

  private void brokerCrash(Workload w) {
    fault("Fault 3: SIGKILL of the Kafka broker under traffic, restarted after 10 s");
    Instant killAt = Instant.now().plusSeconds(3);
    Instant until = killAt.plusSeconds(10);
    CompletableFuture<Integer> traffic =
        CompletableFuture.supplyAsync(() -> w.runUntil(() -> Instant.now().isAfter(until), 4));
    ChaosEnvironment.sleep(Duration.between(Instant.now(), killAt));
    env.kill(ChaosEnvironment.KAFKA);
    ChaosEnvironment.sleep(Duration.ofSeconds(10));
    int done = traffic.join();
    long backlog = db.count("SELECT count(*) FROM ledger.outbox_events WHERE published_at IS NULL");
    Duration restart = env.restart(ChaosEnvironment.KAFKA);
    say(
        done
            + " operations committed while the broker was down; "
            + backlog
            + " events waiting in the outbox; broker healthy after "
            + restart.toMillis()
            + " ms");
  }

  private void summary(Workload w, String ledger, OracleReport report, int unresolved) {
    String scope = "ledger_id = '" + ledger + "'";
    say("Summary");
    line(
        "faults injected",
        faults.size() + " " + faults.stream().map(f -> f.substring(0, 7)).toList());
    line("client operations", w.summary());
    line("operations retried by the client", w.retried());
    line("operations left unresolved", unresolved);
    line(
        "payments by status",
        db.query(
            "SELECT status, count(*) AS n FROM ledger.payment_intents WHERE "
                + scope
                + " GROUP BY status ORDER BY status"));
    line(
        "refunds by status",
        db.query(
            "SELECT r.status, count(*) AS n FROM ledger.payment_refunds r"
                + " JOIN ledger.payment_intents p ON p.id = r.payment_id WHERE p."
                + scope
                + " GROUP BY r.status ORDER BY r.status"));
    line(
        "settlement batches",
        db.query(
            "SELECT status, count(*) AS n, sum(item_count) AS items FROM ledger.settlement_batches"
                + " GROUP BY status ORDER BY status"));
    line(
        "inbound files",
        db.query(
            "SELECT kind, status, count(*) AS n FROM ledger.inbound_files GROUP BY kind, status"
                + " ORDER BY kind, status"));
    line(
        "settlement report lines",
        db.query(
            "SELECT classification, count(*) AS n FROM ledger.settlement_report_lines"
                + " GROUP BY classification ORDER BY classification"));
    line(
        "reconciliation breaks",
        db.query(
            "SELECT kind, status, count(*) AS n FROM ledger.reconciliation_breaks"
                + " GROUP BY kind, status ORDER BY kind, status"));
    for (OracleReport.Check c : report.checks()) {
      line((c.passed() ? "PASS " : "FAIL ") + c.name(), c.detail());
    }
    say(
        report.passed()
            ? "Oracle PASSED: duplicate effects 0, verifier violations 0, balance drift 0. Reports in "
                + env.reportDirectory()
            : "Oracle FAILED: " + report.failures());
  }

  private void fault(String description) {
    faults.add(description);
    say(description);
  }

  private static void line(String label, Object value) {
    System.out.println("    " + label + ": " + value);
  }

  private static void say(String line) {
    System.out.println("[demo " + Instant.now().toString().substring(11, 19) + "] " + line);
  }
}
