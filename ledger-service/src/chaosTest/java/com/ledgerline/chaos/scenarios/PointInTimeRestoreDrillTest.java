package com.ledgerline.chaos.scenarios;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.chaos.api.HttpJson.Response;
import com.ledgerline.chaos.api.LedgerlineClient;
import com.ledgerline.chaos.env.ChaosEnvironment;
import com.ledgerline.chaos.env.Processes;
import com.ledgerline.chaos.oracle.KafkaEvents;
import com.ledgerline.chaos.oracle.OracleReport;
import com.ledgerline.chaos.workload.Operation;
import com.ledgerline.chaos.workload.Workload;
import java.time.Duration;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.Set;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.atomic.AtomicBoolean;
import org.junit.jupiter.api.Test;

/**
 * Backup and point-in-time restore drill. A base backup is taken with pg_basebackup while WAL is
 * archived continuously; the database is then restored into fresh containers twice: once to a
 * chosen instant T, which must reproduce the state at T exactly, and once after the primary is
 * killed mid-write, replaying every archived segment, to measure the data actually lost.
 */
class PointInTimeRestoreDrillTest extends ChaosScenario {

  private static final String RESTORE = ChaosEnvironment.RESTORE_CONTAINER;
  private static final String NETWORK = ChaosEnvironment.PROJECT + "_default";
  private static final String PGDATA = "/var/lib/postgresql/18/docker";
  private static final String PROJECTION_HEALTH = "/v1/admin/projections/merchant-activity/health";
  private static final String COUNTS =
      "SELECT (SELECT count(*) FROM ledger.ledger_transactions) || ',' || (SELECT count(*) FROM ledger.entries)"
          + " || ',' || (SELECT count(*) FROM ledger.outbox_events) || ',' || (SELECT count(*) FROM ledger.payment_intents)"
          + " || ',' || (SELECT count(*) FROM ledger.payment_refunds) || ',' || (SELECT coalesce(sum(posted_debits - posted_credits), 0) FROM ledger.account_balances)";

  @Test
  void restoreToAPointInTimeAndAfterLosingThePrimary() throws Exception {
    try {
      drill();
    } finally {
      env.removeRestoredInstance();
      removeRestore();
    }
  }

  private void drill() throws Exception {
    Map<String, Object> o = new LinkedHashMap<>();
    Workload w = workload(1001);
    w.run(60, 6);
    w.drain(Duration.ofMinutes(2));
    oracle.quiesce(Duration.ofMinutes(3));

    exec(ChaosEnvironment.container(ChaosEnvironment.POSTGRES), "rm", "-rf", "/base-backups/drill");
    Instant backupStart = Instant.now();
    exec(
        ChaosEnvironment.container(ChaosEnvironment.POSTGRES),
        "pg_basebackup",
        "-h",
        "/var/run/postgresql",
        "-U",
        "postgres",
        "-D",
        "/base-backups/drill",
        "-Ft",
        "-z",
        "-X",
        "stream",
        "-c",
        "fast");
    o.put("baseBackupSeconds", Duration.between(backupStart, Instant.now()).toSeconds());
    o.put(
        "baseBackupFiles",
        exec(
                ChaosEnvironment.container(ChaosEnvironment.POSTGRES),
                "ls",
                "-l",
                "/base-backups/drill")
            .trim());

    w.run(60, 6);
    w.drain(Duration.ofMinutes(2));
    oracle.quiesce(Duration.ofMinutes(3));
    String countsAtT = db.strings(COUNTS).getFirst();
    String target =
        db.strings(
                "SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD HH24:MI:SS.US') || '+00'")
            .getFirst();
    ChaosEnvironment.sleep(Duration.ofSeconds(2));
    Set<String> receiverBefore = receiverDeliveries();
    w.run(60, 6);
    w.drain(Duration.ofMinutes(2));
    oracle.quiesce(Duration.ofMinutes(3));
    String countsAfter = db.strings(COUNTS).getFirst();
    switchAndAwaitArchive();

    Instant restoreStart = Instant.now();
    startRestore("recovery_target_time = '" + target + "'\nrecovery_target_action = 'promote'\n");
    awaitPromoted();
    long databaseRestoredMs = Duration.between(restoreStart, Instant.now()).toMillis();
    String restoredCounts = restoreQuery(COUNTS);
    Duration appStart = env.startRestoredInstance();
    LedgerlineClient restoredApi =
        new LedgerlineClient(
            env.appUrl(ChaosEnvironment.APP_RESTORE),
            env.awaitTokens(ChaosEnvironment.APP_1, 1).getFirst());
    String ledger = w.fixture().ledgerId();
    Response verification = restoredApi.post("/v1/ledgers/" + ledger + "/verification-runs", null);
    Response rebuild =
        restoredApi.post("/v1/ledgers/" + ledger + "/balance-rebuilds", Map.of("mode", "VERIFY"));
    long rtoPointInTime = Duration.between(restoreStart, Instant.now()).toMillis();
    String restoredUnpublished =
        restoreQuery("SELECT count(*) FROM ledger.outbox_events WHERE published_at IS NULL");
    Response healthRestored = restoredApi.get(PROJECTION_HEALTH);
    db.execute(
        "COPY (SELECT * FROM ledger.merchant_activity WHERE event_id IN (SELECT id FROM"
            + " ledger.outbox_events WHERE created_at > '"
            + target
            + "')) TO '/base-backups/projection-after-target.csv' WITH (FORMAT csv)");
    String loadedRows =
        restoreQuery(
            "COPY ledger.merchant_activity FROM '/base-backups/projection-after-target.csv'"
                + " WITH (FORMAT csv)");
    Response healthDiverged = restoredApi.get(PROJECTION_HEALTH);
    env.removeRestoredInstance();
    String newestRestored =
        restoreQuery(
            "SELECT coalesce(max(created_at)::text, 'none') FROM ledger.ledger_transactions");
    String trialBalance =
        restoreQuery(
            "SELECT count(*) FROM (SELECT currency FROM ledger.entries WHERE status = 'POSTED' GROUP BY currency"
                + " HAVING sum(CASE direction WHEN 'DEBIT' THEN amount_minor ELSE -amount_minor END) <> 0) t");
    String drift =
        restoreQuery(
            "SELECT count(*) FROM ledger.account_balances b WHERE b.posted_debits <> (SELECT coalesce(sum(amount_minor), 0)"
                + " FROM ledger.entries e WHERE e.account_id = b.account_id AND e.status = 'POSTED' AND e.direction = 'DEBIT')"
                + " OR b.posted_credits <> (SELECT coalesce(sum(amount_minor), 0) FROM ledger.entries e"
                + " WHERE e.account_id = b.account_id AND e.status = 'POSTED' AND e.direction = 'CREDIT')");
    Set<String> restoredEvents =
        new HashSet<>(
            List.of(
                restoreQuery("SELECT string_agg(id::text, ',') FROM ledger.outbox_events")
                    .split(",")));
    Set<String> restoredDeliveries =
        new HashSet<>(
            List.of(
                restoreQuery(
                        "SELECT coalesce(string_agg(id::text, ','), '') FROM ledger.webhook_deliveries")
                    .split(",")));
    Set<String> restoredCaptureKeys =
        new HashSet<>(
            List.of(
                restoreQuery(
                        "SELECT coalesce(string_agg(DISTINCT processor_idempotency_key, ','), '') FROM ledger.payment_attempts WHERE operation = 'CAPTURE'")
                    .split(",")));
    Map<String, Integer> kafka = KafkaEvents.read(env.kafkaBootstrap()).eventIds();
    long eventsOnlyDownstream =
        kafka.keySet().stream().filter(id -> !restoredEvents.contains(id)).count();
    long deliveriesOnlyAtReceiver =
        receiverDeliveries().stream().filter(id -> !restoredDeliveries.contains(id)).count();
    long capturesOnlyAtProcessor = 0;
    for (var sim : simulators.values()) {
      for (var op : sim.get("/admin/settled-operations").require(200).body()) {
        if (op.path("operation").asString().equals("CAPTURE")
            && !restoredCaptureKeys.contains(op.path("merchantReference").asString())) {
          capturesOnlyAtProcessor++;
        }
      }
    }
    removeRestore();
    o.put("targetTime", target);
    o.put("countsAtTarget", countsAtT);
    o.put("countsRestored", restoredCounts);
    o.put("countsAtEndOfWrites", countsAfter);
    o.put("newestRestoredTransaction", newestRestored);
    o.put("restoredUnbalancedCurrencies", trialBalance);
    o.put("restoredAccountsWithDrift", drift);
    o.put("databaseRestoredMs", databaseRestoredMs);
    o.put("restoredAppHealthyAfterMs", appStart.toMillis());
    o.put(
        "restoredVerification",
        verification.status()
            + " "
            + verification.path("status").asString()
            + " violations="
            + verification.path("violations").size());
    o.put(
        "restoredBalanceRebuild",
        rebuild.status() + " differences=" + rebuild.path("differences").size());
    o.put("restoredUnpublishedOutboxRows", restoredUnpublished);
    o.put("rtoPointInTimeMs", rtoPointInTime);
    o.put("projectionHealthOnRestoredDatabase", healthSummary(healthRestored));
    o.put("projectionRowsFromAfterTargetLoaded", loadedRows);
    o.put("projectionHealthWithRowsFromAfterTarget", healthSummary(healthDiverged));
    o.put("eventsInKafkaUnknownToRestoredLedger", eventsOnlyDownstream);
    o.put("webhookDeliveriesReceivedUnknownToRestoredLedger", deliveriesOnlyAtReceiver);
    o.put("receiverDeliveriesBeforeTarget", receiverBefore.size());
    o.put("processorCapturesUnknownToRestoredLedger", capturesOnlyAtProcessor);

    AtomicBoolean stop = new AtomicBoolean();
    List<Response> acknowledged = new ArrayList<>();
    CompletableFuture<Void> writer =
        CompletableFuture.runAsync(() -> {
          Random r = new Random(1002);
          while (!stop.get()) {
            w.posting(r);
            Operation last = w.operations().getLast();
            if (last.succeeded()) {
              synchronized (acknowledged) {
                acknowledged.add(last.last());
              }
            }
          }
        });
    ChaosEnvironment.sleep(Duration.ofSeconds(25));
    Instant disaster = Instant.now();
    env.kill(ChaosEnvironment.POSTGRES);
    stop.set(true);
    writer.join();
    Instant restore2Start = Instant.now();
    startRestore("");
    awaitPromoted();
    long rtoFullReplay = Duration.between(restore2Start, Instant.now()).toMillis();
    Set<String> recovered =
        new HashSet<>(
            List.of(
                restoreQuery(
                        "SELECT coalesce(string_agg(id::text, ','), '') FROM ledger.ledger_transactions WHERE ledger_id = '"
                            + w.fixture().ledgerId()
                            + "'")
                    .split(",")));
    List<Response> lost;
    synchronized (acknowledged) {
      lost =
          acknowledged.stream().filter(r -> !recovered.contains(r.path("id").asString())).toList();
    }
    String newestRecovered =
        restoreQuery("SELECT max(created_at)::text FROM ledger.ledger_transactions");
    Instant newestRecoveredAt =
        Instant.EPOCH.plus(
            Long.parseLong(
                restoreQuery(
                    "SELECT (extract(epoch FROM max(created_at)) * 1000000)::bigint FROM ledger.ledger_transactions")),
            ChronoUnit.MICROS);
    removeRestore();
    o.put("postingsAcknowledgedBeforeKill", acknowledged.size());
    o.put("acknowledgedPostingsLost", lost.size());
    o.put("newestRecoveredTransaction", newestRecovered);
    o.put("rpoSeconds", Duration.between(newestRecoveredAt, disaster).toMillis() / 1000.0);
    o.put("rtoFullReplayMs", rtoFullReplay);

    env.restart(ChaosEnvironment.POSTGRES);
    w.drain(Duration.ofMinutes(2));
    OracleReport report = verify("pitr-restore-drill", List.of(w));
    o.forEach(report::observe);
    assertThat(restoredCounts)
        .as("state restored to T equals the state observed at T")
        .isEqualTo(countsAtT);
    assertThat(countsAfter).isNotEqualTo(countsAtT);
    assertThat(trialBalance).isEqualTo("0");
    assertThat(verification.status()).as(verification.raw()).isIn(200, 201);
    assertThat(verification.path("status").asString()).isEqualTo("PASSED");
    assertThat(rebuild.status()).as(rebuild.raw()).isEqualTo(201);
    assertThat(rebuild.path("differences").isEmpty()).isTrue();
    assertThat(healthRestored.path("healthy").asBoolean())
        .as("projection restored with the ledger: %s", healthRestored.raw())
        .isTrue();
    assertThat(healthDiverged.path("healthy").asBoolean())
        .as("projection holding facts after the restore point: %s", healthDiverged.raw())
        .isFalse();
    assertThat(drift).isEqualTo("0");
    assertRecovered(report);
  }

  private static String healthSummary(Response health) {
    return health.status()
        + " healthy="
        + health.path("healthy").asBoolean()
        + " consistent="
        + health.path("consistent").asInt()
        + " lagging="
        + health.path("lagging").asInt()
        + " mismatches="
        + health.path("mismatches").size();
  }

  private void switchAndAwaitArchive() {
    String segment = db.strings("SELECT pg_walfile_name(pg_switch_wal())").getFirst();
    awaitTrue(
        "WAL segment " + segment + " archived",
        () -> {
          String last =
              db.strings("SELECT coalesce(last_archived_wal, '') FROM pg_stat_archiver").getFirst();
          return last.compareTo(segment) >= 0;
        },
        Duration.ofMinutes(2));
  }

  private void startRestore(String recoverySettings) {
    removeRestore();
    String script =
        String.join(
            "\n",
            "set -e",
            "D=" + PGDATA,
            "mkdir -p $D",
            "tar -xzf /base-backups/drill/base.tar.gz -C $D",
            "tar -xzf /base-backups/drill/pg_wal.tar.gz -C $D/pg_wal",
            "cat >> $D/postgresql.auto.conf <<'CONF'",
            "restore_command = 'cp /wal-archive/%f %p'",
            recoverySettings.strip(),
            "CONF",
            "touch $D/recovery.signal",
            "chown -R postgres:postgres /var/lib/postgresql",
            "chmod 700 $D",
            "exec gosu postgres postgres -D $D -c archive_mode=off");
    run(
        "run",
        "-d",
        "--name",
        RESTORE,
        "--network",
        NETWORK,
        "-v",
        ChaosEnvironment.PROJECT + "_base-backups:/base-backups:ro",
        "-v",
        ChaosEnvironment.PROJECT + "_wal-archive:/wal-archive:ro",
        "--entrypoint",
        "bash",
        "postgres:18.7",
        "-c",
        script);
  }

  private void awaitPromoted() {
    awaitTrue(
        "restored server promoted",
        () -> {
          Processes.Result r =
              env.docker(
                  Duration.ofSeconds(20),
                  "exec",
                  RESTORE,
                  "psql",
                  "-U",
                  "postgres",
                  "-d",
                  "ledgerline",
                  "-tAc",
                  "SELECT pg_is_in_recovery()");
          if (r.exitCode() != 0
              && env.docker(Duration.ofSeconds(20), "inspect", "-f", "{{.State.Running}}", RESTORE)
                  .output()
                  .trim()
                  .equals("false")) {
            throw new IllegalStateException(
                "restore container exited:\n"
                    + env.docker(Duration.ofSeconds(20), "logs", "--tail", "40", RESTORE).output());
          }
          return r.exitCode() == 0 && r.output().trim().equals("f");
        },
        Duration.ofMinutes(5));
  }

  private String restoreQuery(String sql) {
    Processes.Result r =
        env.docker(
            Duration.ofSeconds(60),
            "exec",
            RESTORE,
            "psql",
            "-U",
            "postgres",
            "-d",
            "ledgerline",
            "-tAc",
            sql);
    if (r.exitCode() != 0) {
      throw new IllegalStateException("restore query failed: " + r.output());
    }
    return r.output().trim();
  }

  private void removeRestore() {
    env.docker(Duration.ofSeconds(60), "rm", "-f", "-v", RESTORE);
  }

  private String exec(String container, String... command) {
    List<String> args = new ArrayList<>(List.of("exec", "-u", "postgres", container));
    args.addAll(List.of(command));
    return run(args.toArray(String[]::new));
  }

  private String run(String... args) {
    Processes.Result r = env.docker(Duration.ofMinutes(5), args);
    if (r.exitCode() != 0) {
      throw new IllegalStateException(
          "docker " + String.join(" ", args) + " failed:\n" + r.output());
    }
    return r.output();
  }

  private Set<String> receiverDeliveries() {
    Set<String> ids = new HashSet<>();
    receiver
        .get("/received")
        .require(200)
        .path("deliveries")
        .properties()
        .forEach(e -> ids.add(e.getKey()));
    return ids;
  }
}
