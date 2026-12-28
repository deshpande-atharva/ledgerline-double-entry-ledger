package com.ledgerline.chaos.scenarios;

import com.ledgerline.chaos.env.ChaosEnvironment;
import com.ledgerline.chaos.env.Toxiproxy;
import com.ledgerline.chaos.oracle.OracleReport;
import java.time.Duration;
import java.util.Map;
import org.junit.jupiter.api.Test;

/**
 * PostgreSQL faults under load: connection resets, latency beyond lock_timeout, kill and restart.
 */
class DatabaseFaultsTest extends ChaosScenario {

  @Test
  void connectionResets() {
    FaultRun run =
        runWithFault(
            101,
            6,
            Duration.ofSeconds(15),
            () -> {
              toxiproxy.add(
                  Toxiproxy.POSTGRES, "reset-up", "reset_peer", "upstream", Map.of("timeout", 500));
              toxiproxy.add(
                  Toxiproxy.POSTGRES,
                  "reset-down",
                  "reset_peer",
                  "downstream",
                  Map.of("timeout", 500));
            },
            toxiproxy::reset);
    assertRecovered(verifyAndObserve("1-postgres-connection-reset", run));
  }

  @Test
  void latencyBeyondLockTimeout() {
    FaultRun run =
        runWithFault(
            102,
            6,
            Duration.ofSeconds(20),
            () -> {
              toxiproxy.latency(Toxiproxy.POSTGRES, "downstream", 6_000, 500);
            },
            toxiproxy::reset);
    assertRecovered(verifyAndObserve("2-postgres-latency-beyond-lock-timeout", run));
  }

  @Test
  void killAndRestartWithPersistentVolume() {
    long[] restartMs = new long[1];
    FaultRun run =
        runWithFault(
            103,
            6,
            Duration.ofSeconds(10),
            () -> env.kill(ChaosEnvironment.POSTGRES),
            () -> restartMs[0] = env.restart(ChaosEnvironment.POSTGRES).toMillis());
    OracleReport report = verifyAndObserve("3-postgres-sigkill-and-restart", run);
    report.observe("postgresRestartToHealthyMs", restartMs[0]);
    assertRecovered(report);
  }
}
