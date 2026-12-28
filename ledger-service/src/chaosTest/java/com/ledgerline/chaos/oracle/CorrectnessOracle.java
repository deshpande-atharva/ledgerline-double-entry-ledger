package com.ledgerline.chaos.oracle;

import com.ledgerline.chaos.api.HttpJson;
import com.ledgerline.chaos.api.HttpJson.Response;
import com.ledgerline.chaos.api.LedgerlineClient;
import com.ledgerline.chaos.env.ChaosDatabase;
import com.ledgerline.chaos.env.ChaosEnvironment;
import com.ledgerline.chaos.workload.Operation;
import com.ledgerline.chaos.workload.Workload;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.TreeMap;
import java.util.TreeSet;
import tools.jackson.databind.JsonNode;

/**
 * One reusable definition of "the platform recovered correctly". It first waits until the system is
 * quiet (no payment or refund in flight, no unpublished outbox row, no unconsumed event, no open
 * webhook delivery, no running batch job), then checks the ledger, the processors, Kafka, the
 * projection and the webhook receivers against each other.
 */
public final class CorrectnessOracle {

  private static final Set<String> IN_FLIGHT =
      Set.of(
          "AUTHORIZING",
          "CAPTURING",
          "CANCELING",
          "AUTH_UNKNOWN",
          "CAPTURE_UNKNOWN",
          "CANCEL_UNKNOWN");

  private final ChaosEnvironment environment;
  private final ChaosDatabase db;
  private final LedgerlineClient client;
  private final Map<String, HttpJson> simulators;
  private final HttpJson receiver;

  public CorrectnessOracle(
      ChaosEnvironment environment,
      ChaosDatabase db,
      LedgerlineClient client,
      Map<String, HttpJson> simulators,
      HttpJson receiver) {
    this.environment = environment;
    this.db = db;
    this.client = client;
    this.simulators = simulators;
    this.receiver = receiver;
  }

  /** Waits for quiescence, then runs every check and writes the JSON and text reports. */
  public OracleReport verify(String scenario, List<Workload> workloads, Duration quiesceTimeout) {
    Instant begin = Instant.now();
    OracleReport report = new OracleReport(scenario);
    Map<String, Long> remaining = quiesce(quiesceTimeout);
    long busy = remaining.values().stream().mapToLong(Long::longValue).sum();
    report.check(
        "quiesced",
        busy == 0,
        busy == 0
            ? "quiet after " + Duration.between(begin, Instant.now()).toSeconds() + " s"
            : "still busy: " + remaining);
    report.fact("quiesceSeconds", Duration.between(begin, Instant.now()).toSeconds());
    workloadsResolved(report, workloads);
    verifier(report);
    rebuild(report);
    trialBalance(report);
    noDuplicateEffects(report, workloads);
    processors(report);
    outboxAndKafka(report);
    projection(report);
    webhooks(report);
    batchJobs(report);
    report.write(environment.reportDirectory());
    System.out.println(report.text());
    return report;
  }

  /** Counts of work still in progress, by kind; all zero when the platform is quiet. */
  public Map<String, Long> busy() {
    Map<String, Long> b = new LinkedHashMap<>();
    b.put(
        "paymentsInFlight",
        db.count(
            "SELECT count(*) FROM ledger.payment_intents WHERE status IN ("
                + String.join(",", IN_FLIGHT.stream().map(s -> "'" + s + "'").toList())
                + ") OR fence_state = 'PENDING'"));
    b.put(
        "refundsInFlight",
        db.count(
            "SELECT count(*) FROM ledger.payment_refunds WHERE status IN ('PROCESSING','UNKNOWN')"));
    b.put(
        "attemptsPending",
        db.count("SELECT count(*) FROM ledger.payment_attempts WHERE outcome = 'PENDING'"));
    b.put(
        "outboxBacklog",
        db.count("SELECT count(*) FROM ledger.outbox_events WHERE published_at IS NULL"));
    b.put(
        "webhookConsumerLag",
        db.count(
            "SELECT count(*) FROM ledger.outbox_events o WHERE o.topic IN ('ledgerline.payments','ledgerline.payouts')"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.consumed_events c WHERE c.consumer_name = 'webhooks' AND c.event_id = o.id)"));
    b.put(
        "projectionConsumerLag",
        db.count(
            "SELECT count(*) FROM ledger.outbox_events o, ledger.projection_state p WHERE p.projection_name = 'merchant-activity'"
                + " AND o.topic = 'ledgerline.payments' AND NOT EXISTS (SELECT 1 FROM ledger.consumed_events c"
                + " WHERE c.consumer_name = 'merchant-activity-v' || p.active_version AND c.event_id = o.id)"));
    b.put("parkedEvents", db.count("SELECT count(*) FROM ledger.parked_events"));
    b.put(
        "webhookDeliveriesOpen",
        db.count(
            "SELECT count(*) FROM ledger.webhook_deliveries WHERE status IN ('PENDING','DELIVERING')"));
    b.put(
        "batchJobsRunning",
        db.count(
            "SELECT count(*) FROM batch.batch_job_execution WHERE status IN ('STARTING','STARTED','STOPPING')"));
    return b;
  }

  public Map<String, Long> quiesce(Duration timeout) {
    Instant deadline = Instant.now().plus(timeout);
    Map<String, Long> b = busy();
    while (b.values().stream().anyMatch(v -> v > 0) && Instant.now().isBefore(deadline)) {
      ChaosEnvironment.sleep(Duration.ofSeconds(3));
      b = busy();
    }
    Map<String, Long> nonZero = new TreeMap<>();
    b.forEach((k, v) -> {
      if (v > 0) {
        nonZero.put(k, v);
      }
    });
    return nonZero;
  }

  private void workloadsResolved(OracleReport report, List<Workload> workloads) {
    List<String> unresolved = new ArrayList<>();
    Map<String, Map<String, Integer>> summary = new TreeMap<>();
    for (Workload w : workloads) {
      w.pending().forEach(op -> unresolved.add(op.toString()));
      w.summary()
          .forEach((k, v) ->
              summary.merge(
                  k,
                  v,
                  (a, b) -> {
                    Map<String, Integer> m = new TreeMap<>(a);
                    b.forEach((x, y) -> m.merge(x, y, Integer::sum));
                    return m;
                  }));
    }
    report.fact("operations", summary);
    report.fact("operationsRetried", workloads.stream().mapToLong(Workload::retried).sum());
    report.check(
        "client operations definite",
        unresolved.isEmpty(),
        unresolved.isEmpty()
            ? "every operation has a definite outcome"
            : unresolved.size() + " unresolved: " + head(unresolved));
  }

  private List<String> ledgers() {
    return db.strings("SELECT id FROM ledger.ledgers ORDER BY created_at");
  }

  private void verifier(OracleReport report) {
    List<String> failures = new ArrayList<>();
    Map<String, Integer> reviewItems = new TreeMap<>();
    for (String ledgerId : ledgers()) {
      Response run = client.post("/v1/ledgers/" + ledgerId + "/verification-runs", null);
      if (run.status() != 201
          || !"PASSED".equals(run.path("status").asString())
          || !run.path("violations").isEmpty()) {
        failures.add(ledgerId + " -> " + run.status() + " " + truncate(run.raw()));
      }
      run.path("warnings")
          .forEach(w ->
              reviewItems.merge(
                  w.path("severity").asString() + " " + w.path("check").asString(),
                  1,
                  Integer::sum));
    }
    report.fact("reviewItems", reviewItems);
    report.check(
        "verifier: zero violations",
        failures.isEmpty(),
        failures.isEmpty() ? ledgers().size() + " ledgers PASSED" : head(failures));
  }

  private void rebuild(OracleReport report) {
    List<String> failures = new ArrayList<>();
    for (String ledgerId : ledgers()) {
      Response r =
          client.post("/v1/ledgers/" + ledgerId + "/balance-rebuilds", Map.of("mode", "VERIFY"));
      if (r.status() != 201 || !r.path("differences").isEmpty()) {
        failures.add(ledgerId + " -> " + r.status() + " " + truncate(r.raw()));
      }
    }
    report.check(
        "balance rebuild VERIFY: zero drift",
        failures.isEmpty(),
        failures.isEmpty() ? "no differences" : head(failures));
  }

  private void trialBalance(OracleReport report) {
    List<Map<String, Object>> rows =
        db.query(
            "SELECT status, currency, sum(CASE direction WHEN 'DEBIT' THEN amount_minor ELSE -amount_minor END) AS net"
                + " FROM ledger.entries WHERE status <> 'DISCARDED' GROUP BY status, currency"
                + " HAVING sum(CASE direction WHEN 'DEBIT' THEN amount_minor ELSE -amount_minor END) <> 0");
    report.check(
        "trial balance zero per currency",
        rows.isEmpty(),
        rows.isEmpty()
            ? "posted and pending entries net to zero in every currency"
            : rows.toString());
  }

  private void noDuplicateEffects(OracleReport report, List<Workload> workloads) {
    List<String> problems = new ArrayList<>();
    expectEqual(
        problems,
        "card capture transactions",
        "SELECT count(*) FROM ledger.ledger_transactions WHERE kind = 'PAYMENT_CAPTURE'",
        "SELECT count(*) FROM ledger.payment_intents WHERE capture_transaction_id IS NOT NULL");
    expectEqual(
        problems,
        "captured card payments with a capture transaction",
        "SELECT count(*) FROM ledger.payment_intents WHERE method = 'CARD' AND status IN ('CAPTURED','PARTIALLY_REFUNDED','REFUNDED')",
        "SELECT count(*) FROM ledger.payment_intents WHERE method = 'CARD' AND status IN ('CAPTURED','PARTIALLY_REFUNDED','REFUNDED') AND capture_transaction_id IS NOT NULL");
    expectEqual(
        problems,
        "fee transactions",
        "SELECT count(*) FROM ledger.ledger_transactions WHERE kind = 'PAYMENT_FEE'",
        "SELECT count(*) FROM ledger.payment_intents WHERE fee_transaction_id IS NOT NULL");
    expectEqual(
        problems,
        "refund transactions",
        "SELECT count(*) FROM ledger.ledger_transactions WHERE kind = 'REFUND'",
        "SELECT count(*) FROM ledger.payment_refunds WHERE status = 'SUCCEEDED' AND refund_transaction_id IS NOT NULL");
    expectEqual(
        problems,
        "succeeded refunds with a transaction",
        "SELECT count(*) FROM ledger.payment_refunds WHERE status = 'SUCCEEDED'",
        "SELECT count(*) FROM ledger.payment_refunds WHERE refund_transaction_id IS NOT NULL");
    expectEqual(
        problems,
        "payment-managed holds",
        "SELECT count(*) FROM ledger.holds WHERE managed_by = 'PAYMENTS'",
        "SELECT count(*) FROM ledger.payment_intents WHERE hold_id IS NOT NULL");
    long keyed =
        db.count(
            "SELECT count(*) FROM (SELECT api_key_id, idempotency_key FROM ledger.payment_idempotency_keys"
                + " WHERE operation = 'CREATE_PAYMENT' GROUP BY 1, 2 HAVING count(DISTINCT payment_id) > 1) d");
    if (keyed > 0) {
      problems.add(keyed + " payment idempotency keys map to several payments");
    }
    for (Workload w : workloads) {
      if (w.fixture() == null) {
        continue;
      }
      String ledger = w.fixture().ledgerId();
      List<Operation> ops = w.operations();
      expectCount(
          problems,
          "payments of ledger " + ledger,
          ops.stream()
              .filter(o -> o.kind().startsWith("PAYMENT_CARD") || o.kind().equals("PAYMENT_WALLET"))
              .filter(o -> o.succeeded() || (o.definite() && o.last().status() == 503))
              .count(),
          "SELECT count(*) FROM ledger.payment_intents WHERE ledger_id = '" + ledger + "'");
      expectCount(
          problems,
          "standard transactions of ledger " + ledger,
          ops.stream()
              .filter(o -> o.kind().equals("POSTING") || o.kind().equals("FUNDING"))
              .filter(Operation::succeeded)
              .count(),
          "SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = '"
              + ledger
              + "' AND kind = 'STANDARD'");
      expectCount(
          problems,
          "refunds of ledger " + ledger,
          ops.stream().filter(o -> o.kind().equals("REFUND")).filter(Operation::succeeded).count(),
          "SELECT count(*) FROM ledger.payment_refunds WHERE ledger_id = '" + ledger + "'");
      expectCount(
          problems,
          "FX conversions of ledger " + ledger,
          ops.stream().filter(o -> o.kind().equals("FX")).filter(Operation::succeeded).count(),
          "SELECT count(*) FROM ledger.fx_conversions WHERE ledger_id = '" + ledger + "'");
      expectCount(
          problems,
          "client holds of ledger " + ledger,
          ops.stream().filter(o -> o.kind().equals("HOLD")).filter(Operation::succeeded).count(),
          "SELECT count(*) FROM ledger.holds WHERE ledger_id = '"
              + ledger
              + "' AND managed_by IS NULL");
    }
    report.check(
        "no duplicate ledger effect",
        problems.isEmpty(),
        problems.isEmpty()
            ? "one effect per operation and per idempotency key"
            : String.join("; ", problems));
  }

  private void processors(OracleReport report) {
    Map<String, JsonNode> authorizations = new HashMap<>();
    Set<String> settledCaptures = new TreeSet<>();
    Set<String> settledRefunds = new TreeSet<>();
    Map<String, Object> stats = new LinkedHashMap<>();
    for (Map.Entry<String, HttpJson> sim : simulators.entrySet()) {
      sim.getValue()
          .get("/admin/authorizations")
          .require(200)
          .body()
          .forEach(a -> authorizations.put(a.path("idempotencyKey").asString(), a));
      sim.getValue()
          .get("/admin/settled-operations")
          .require(200)
          .body()
          .forEach(o -> {
            String op = o.path("operation").asString();
            (op.equals("CAPTURE") ? settledCaptures : settledRefunds)
                .add(o.path("merchantReference").asString());
          });
      stats.put(sim.getKey(), sim.getValue().get("/admin/stats").require(200).body());
    }
    report.fact("simulatorStats", stats);
    List<String> problems = new ArrayList<>();
    Set<String> ledgerCaptures =
        new TreeSet<>(
            db.strings(
                "SELECT processor_idempotency_key FROM ledger.payment_attempts WHERE operation = 'CAPTURE' AND outcome = 'SUCCEEDED'"
                    + " UNION SELECT a.processor_idempotency_key FROM ledger.processor_callbacks c"
                    + " JOIN ledger.payment_attempts a ON a.id = c.attempt_id WHERE c.status = 'APPLIED'"
                    + " AND a.operation = 'CAPTURE' AND c.raw_body::jsonb ->> 'outcome' = 'SUCCEEDED'"));
    Set<String> ledgerRefunds =
        new TreeSet<>(
            db.strings(
                "SELECT DISTINCT a.processor_idempotency_key FROM ledger.payment_attempts a JOIN ledger.payment_refunds r ON r.id = a.refund_id"
                    + " WHERE a.operation = 'REFUND' AND r.status = 'SUCCEEDED'"));
    compareSets(
        problems,
        "captures applied by processors vs captures confirmed by the ledger",
        settledCaptures,
        ledgerCaptures);
    compareSets(
        problems,
        "refunds applied by processors vs refunds confirmed by the ledger",
        settledRefunds,
        ledgerRefunds);
    Map<String, Map<String, Object>> payments = new HashMap<>();
    for (Map<String, Object> row :
        db.query(
            "SELECT p.id::text AS id, p.status, coalesce(p.captured_amount_minor, 0) AS captured,"
                + " coalesce((SELECT sum(r.amount_minor) FROM ledger.payment_refunds r WHERE r.payment_id = p.id AND r.status = 'SUCCEEDED'), 0) AS refunded"
                + " FROM ledger.payment_intents p WHERE p.method = 'CARD'")) {
      payments.put((String) row.get("id"), row);
    }
    Map<String, long[]> perPayment = new HashMap<>();
    Map<String, Set<String>> liveStates = new HashMap<>();
    for (JsonNode a : authorizations.values()) {
      String key = a.path("idempotencyKey").asString();
      String paymentId = key.startsWith("pay_") && key.length() > 40 ? key.substring(4, 40) : null;
      if (paymentId == null || !payments.containsKey(paymentId)) {
        problems.add(
            "processor authorization "
                + key
                + " ("
                + a.path("state").asString()
                + ") belongs to no ledger payment");
        continue;
      }
      long[] sums = perPayment.computeIfAbsent(paymentId, k -> new long[2]);
      sums[0] += a.path("capturedMinor").asLong();
      sums[1] += a.path("refundedMinor").asLong();
      if (!a.path("state").asString().equals("VOIDED")) {
        liveStates.computeIfAbsent(paymentId, k -> new TreeSet<>()).add(a.path("state").asString());
      }
    }
    for (Map<String, Object> p : payments.values()) {
      String id = (String) p.get("id");
      String status = (String) p.get("status");
      long[] sums = perPayment.getOrDefault(id, new long[2]);
      long captured = ((Number) p.get("captured")).longValue();
      long refunded = ((Number) p.get("refunded")).longValue();
      if (sums[0] != captured) {
        problems.add(
            "payment "
                + id
                + " "
                + status
                + ": processor captured "
                + sums[0]
                + ", ledger captured "
                + captured);
      }
      if (sums[1] != refunded) {
        problems.add(
            "payment "
                + id
                + " "
                + status
                + ": processor refunded "
                + sums[1]
                + ", ledger refunded "
                + refunded);
      }
      Set<String> live = liveStates.getOrDefault(id, Set.of());
      boolean failed =
          status.equals("FAILED") || status.equals("DECLINED") || status.equals("CANCELED");
      if (failed && (live.contains("AUTHORIZED") || live.contains("CAPTURED"))) {
        problems.add(
            "payment "
                + id
                + " is "
                + status
                + " but the processor still holds an authorization "
                + live);
      }
      if (status.equals("AUTHORIZED") && !live.contains("AUTHORIZED")) {
        problems.add("payment " + id + " is AUTHORIZED but the processor holds " + live);
      }
    }
    List<String> fenced =
        db.strings(
            "SELECT DISTINCT processor_idempotency_key FROM ledger.payment_attempts WHERE operation = 'FENCE' AND outcome = 'SUCCEEDED'");
    for (String key : fenced) {
      JsonNode a = authorizations.get(key);
      if (a != null && !a.path("state").asString().equals("VOIDED")) {
        problems.add(
            "fenced key "
                + key
                + " has an applied authorization in state "
                + a.path("state").asString());
      }
    }
    report.fact("processorAuthorizations", authorizations.size());
    report.fact("fencedKeys", fenced.size());
    report.check(
        "processors agree with the ledger",
        problems.isEmpty(),
        problems.isEmpty()
            ? authorizations.size()
                + " authorizations, "
                + settledCaptures.size()
                + " captures, "
                + settledRefunds.size()
                + " refunds match"
            : head(problems));
  }

  private void outboxAndKafka(OracleReport report) {
    long unpublished =
        db.count("SELECT count(*) FROM ledger.outbox_events WHERE published_at IS NULL");
    Set<String> outbox = new HashSet<>(db.strings("SELECT id::text FROM ledger.outbox_events"));
    Map<String, Integer> inKafka;
    long dltRecords;
    try {
      KafkaEvents.Contents contents = KafkaEvents.read(environment.kafkaBootstrap());
      inKafka = contents.eventIds();
      dltRecords = contents.deadLettered();
    } catch (Exception e) {
      report.check("outbox: every event published and in Kafka", false, "cannot read Kafka: " + e);
      return;
    }
    Set<String> missing = new TreeSet<>(outbox);
    missing.removeAll(inKafka.keySet());
    long duplicates = inKafka.values().stream().filter(c -> c > 1).count();
    report.fact("outboxEvents", outbox.size());
    report.fact("kafkaEventIds", inKafka.size());
    report.fact("eventIdsPublishedMoreThanOnce", duplicates);
    report.fact("deadLetterRecords", dltRecords);
    boolean ok = unpublished == 0 && missing.isEmpty();
    report.check(
        "outbox: every event published and in Kafka",
        ok,
        ok
            ? outbox.size() + " events, " + duplicates + " published more than once (allowed)"
            : unpublished
                + " unpublished, "
                + missing.size()
                + " missing from Kafka: "
                + head(new ArrayList<>(missing)));
    long overConsumed =
        db.count(
            "SELECT count(*) FROM (SELECT projection_version, payment_id, aggregate_version FROM ledger.merchant_activity"
                + " GROUP BY 1, 2, 3 HAVING count(*) > 1) d");
    long consumedForeign =
        db.count(
            "SELECT count(*) FROM ledger.consumed_events c WHERE NOT EXISTS (SELECT 1 FROM ledger.outbox_events o WHERE o.id = c.event_id)");
    report.check(
        "consumers applied each event once",
        overConsumed == 0 && consumedForeign == 0 && dltRecords == 0,
        "duplicate projection rows "
            + overConsumed
            + ", inbox rows without an outbox event "
            + consumedForeign
            + ", dead-lettered "
            + dltRecords);
  }

  private void projection(OracleReport report) {
    Response health = client.get("/v1/admin/projections/merchant-activity/health");
    boolean healthy = health.ok() && health.path("healthy").asBoolean(false);
    report.check(
        "projection health",
        healthy,
        healthy ? "healthy" : health.status() + " " + truncate(health.raw()));
  }

  private void webhooks(OracleReport report) {
    Response received = receiver.get("/received").require(200);
    Set<String> receivedDeliveries = new HashSet<>();
    long repeated = 0;
    for (Map.Entry<String, JsonNode> e : received.path("deliveries").properties()) {
      receivedDeliveries.add(e.getKey());
      if (e.getValue().asLong() > 1) {
        repeated++;
      }
    }
    List<String> succeeded =
        db.strings("SELECT id::text FROM ledger.webhook_deliveries WHERE status = 'SUCCEEDED'");
    Set<String> known = new HashSet<>(db.strings("SELECT id::text FROM ledger.webhook_deliveries"));
    List<String> notReceived =
        succeeded.stream().filter(id -> !receivedDeliveries.contains(id)).toList();
    List<String> phantom = receivedDeliveries.stream().filter(id -> !known.contains(id)).toList();
    long duplicateRows =
        db.count(
            "SELECT count(*) FROM (SELECT endpoint_id, event_id FROM ledger.webhook_deliveries GROUP BY 1, 2 HAVING count(*) > 1) d");
    Map<String, Long> byStatus = new TreeMap<>();
    db.query("SELECT status, count(*) AS n FROM ledger.webhook_deliveries GROUP BY status")
        .forEach(r -> byStatus.put((String) r.get("status"), ((Number) r.get("n")).longValue()));
    report.fact("webhookDeliveries", byStatus);
    report.fact("webhookDeliveriesReceivedMoreThanOnce", repeated);
    boolean ok = notReceived.isEmpty() && phantom.isEmpty() && duplicateRows == 0;
    report.check(
        "webhooks: one delivery per endpoint and event, every success received",
        ok,
        ok
            ? succeeded.size()
                + " succeeded deliveries all received; "
                + repeated
                + " received more than once (at-least-once)"
            : "not received "
                + head(notReceived)
                + "; unknown "
                + head(phantom)
                + "; duplicate rows "
                + duplicateRows);
  }

  private void batchJobs(OracleReport report) {
    List<Map<String, Object>> rows =
        db.query(
            "SELECT i.job_name, e.status, count(*) AS n FROM batch.batch_job_execution e JOIN batch.batch_job_instance i"
                + " ON i.job_instance_id = e.job_instance_id GROUP BY 1, 2 ORDER BY 1, 2");
    report.fact("batchJobExecutions", rows);
    long running =
        rows.stream()
            .filter(r -> Set.of("STARTING", "STARTED", "STOPPING").contains(r.get("status")))
            .mapToLong(r -> ((Number) r.get("n")).longValue())
            .sum();
    report.check(
        "no batch job left running",
        running == 0,
        running == 0 ? "none" : running + " executions still marked running");
  }

  private void expectEqual(List<String> problems, String what, String leftSql, String rightSql) {
    long l = db.count(leftSql);
    long r = db.count(rightSql);
    if (l != r) {
      problems.add(what + ": " + l + " vs " + r);
    }
  }

  private void expectCount(List<String> problems, String what, long expected, String sql) {
    long actual = db.count(sql);
    if (actual != expected) {
      problems.add(what + ": client saw " + expected + ", database has " + actual);
    }
  }

  private static void compareSets(
      List<String> problems, String what, Set<String> processor, Set<String> ledger) {
    if (!processor.equals(ledger)) {
      Set<String> onlyProcessor = new TreeSet<>(processor);
      onlyProcessor.removeAll(ledger);
      Set<String> onlyLedger = new TreeSet<>(ledger);
      onlyLedger.removeAll(processor);
      problems.add(
          what
              + ": only at processor "
              + head(new ArrayList<>(onlyProcessor))
              + ", only in ledger "
              + head(new ArrayList<>(onlyLedger)));
    }
  }

  private static String head(List<String> items) {
    return items.size() <= 5
        ? items.toString()
        : items.subList(0, 5) + " and " + (items.size() - 5) + " more";
  }

  private static String truncate(String s) {
    return s == null ? "" : s.length() > 400 ? s.substring(0, 400) + "..." : s;
  }
}
