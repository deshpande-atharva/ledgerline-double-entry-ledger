package com.ledgerline.chaos.scenarios;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.chaos.api.LedgerlineClient;
import com.ledgerline.chaos.env.ChaosEnvironment;
import com.ledgerline.chaos.env.Toxiproxy;
import com.ledgerline.chaos.oracle.OracleReport;
import com.ledgerline.chaos.workload.Workload;
import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.atomic.AtomicBoolean;
import org.junit.jupiter.api.Test;

/**
 * Two application instances share the database; the one holding relay leadership is SIGKILLed while
 * an outbox backlog is being published. The survivor must take over and publish everything.
 */
class RelayFailoverTest extends ChaosScenario {

  @Test
  void relayLeaderKilledWhileTwoInstancesRun() {
    env.startSecondInstance();
    LedgerlineClient second =
        new LedgerlineClient(
            env.appUrl(ChaosEnvironment.APP_2),
            env.awaitTokens(ChaosEnvironment.APP_2, 1).getFirst());
    awaitTrue(
        "exactly one relay leader",
        () -> leader(client) + leader(second) == 1,
        Duration.ofSeconds(90));
    boolean firstLeads = leader(client) == 1;
    String leaderService = firstLeads ? ChaosEnvironment.APP_1 : ChaosEnvironment.APP_2;
    LedgerlineClient survivor = firstLeads ? second : client;
    Workload w = new Workload(survivor, simulators, env.callbackSecret(), 801);
    w.setUp();
    toxiproxy.latency(Toxiproxy.KAFKA, "downstream", 200, 0);
    AtomicBoolean stop = new AtomicBoolean();
    CompletableFuture<Integer> load = CompletableFuture.supplyAsync(() -> w.runUntil(stop::get, 6));
    awaitTrue(
        "outbox backlog building",
        () -> db.count("SELECT count(*) FROM ledger.outbox_events WHERE published_at IS NULL") > 20,
        Duration.ofSeconds(90));
    long backlogAtKill =
        db.count("SELECT count(*) FROM ledger.outbox_events WHERE published_at IS NULL");
    Instant killed = Instant.now();
    env.kill(leaderService);
    awaitTrue(
        "survivor takes relay leadership", () -> leader(survivor) == 1, Duration.ofMinutes(2));
    long failoverMs = Duration.between(killed, Instant.now()).toMillis();
    toxiproxy.reset();
    ChaosEnvironment.sleep(Duration.ofSeconds(10));
    stop.set(true);
    load.join();
    w.drain(Duration.ofMinutes(3));
    env.restart(leaderService);
    OracleReport report = verify("8-relay-leader-failover", List.of(w));
    report.observe("killedLeader", leaderService);
    report.observe("outboxBacklogAtKill", backlogAtKill);
    report.observe("msFromKillToSurvivorLeadership", failoverMs);
    report.observe("outcomes", w.summary());
    env.stopGracefully(ChaosEnvironment.APP_2);
    assertThat(backlogAtKill).isPositive();
    assertRecovered(report);
  }

  private static int leader(LedgerlineClient instance) {
    try {
      for (String line : instance.getText("/actuator/prometheus").split("\n")) {
        if (line.startsWith("ledger_outbox_relay_leader")) {
          return Double.parseDouble(line.substring(line.lastIndexOf(' ') + 1)) >= 1 ? 1 : 0;
        }
      }
    } catch (RuntimeException unreachable) {
      return 0;
    }
    return 0;
  }
}
