package com.ledgerline.chaos.scenarios;

import com.ledgerline.chaos.env.ChaosEnvironment;
import com.ledgerline.chaos.env.Toxiproxy;
import com.ledgerline.chaos.oracle.OracleReport;
import java.time.Duration;
import org.junit.jupiter.api.Test;

/**
 * Kafka and Schema Registry faults: broker restarts, an app-to-broker partition, a registry outage.
 */
class MessagingFaultsTest extends ChaosScenario {

  @Test
  void brokerGracefulRestart() {
    long[] restartMs = new long[1];
    FaultRun run =
        runWithFault(
            601,
            6,
            Duration.ofSeconds(5),
            () -> env.stopGracefully(ChaosEnvironment.KAFKA),
            () -> restartMs[0] = env.restart(ChaosEnvironment.KAFKA).toMillis());
    OracleReport report = verifyAndObserve("6a-kafka-graceful-restart", run);
    report.observe("kafkaRestartToHealthyMs", restartMs[0]);
    assertRecovered(report);
  }

  @Test
  void brokerKilled() {
    long[] restartMs = new long[1];
    FaultRun run =
        runWithFault(
            602,
            6,
            Duration.ofSeconds(10),
            () -> env.kill(ChaosEnvironment.KAFKA),
            () -> restartMs[0] = env.restart(ChaosEnvironment.KAFKA).toMillis());
    OracleReport report = verifyAndObserve("6b-kafka-sigkill-and-restart", run);
    report.observe("kafkaRestartToHealthyMs", restartMs[0]);
    assertRecovered(report);
  }

  @Test
  void partitionBetweenApplicationAndBroker() {
    long[] backlogAtHeal = new long[1];
    FaultRun run =
        runWithFault(
            603,
            6,
            Duration.ofSeconds(30),
            () -> toxiproxy.enabled(Toxiproxy.KAFKA, false),
            () -> {
              backlogAtHeal[0] =
                  db.count("SELECT count(*) FROM ledger.outbox_events WHERE published_at IS NULL");
              toxiproxy.reset();
            });
    OracleReport report = verifyAndObserve("6c-kafka-partition", run);
    report.observe("outboxBacklogWhenPartitionHealed", backlogAtHeal[0]);
    assertRecovered(report);
  }

  @Test
  void schemaRegistryOutage() {
    FaultRun run =
        runWithFault(
            604,
            6,
            Duration.ofSeconds(30),
            () -> toxiproxy.enabled(Toxiproxy.SCHEMA_REGISTRY, false),
            toxiproxy::reset);
    assertRecovered(verifyAndObserve("6d-schema-registry-outage", run));
  }
}
