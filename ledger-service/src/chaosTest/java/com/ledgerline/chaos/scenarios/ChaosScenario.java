package com.ledgerline.chaos.scenarios;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.chaos.api.HttpJson;
import com.ledgerline.chaos.api.LedgerlineClient;
import com.ledgerline.chaos.env.ChaosDatabase;
import com.ledgerline.chaos.env.ChaosEnvironment;
import com.ledgerline.chaos.env.Toxiproxy;
import com.ledgerline.chaos.oracle.CorrectnessOracle;
import com.ledgerline.chaos.oracle.OracleReport;
import com.ledgerline.chaos.workload.Workload;
import java.time.Duration;
import java.time.Instant;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.function.BooleanSupplier;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;

/** Shared wiring of the fault-injection scenarios: topology, clients, workload and oracle. */
@Tag("chaos")
abstract class ChaosScenario {

  protected ChaosEnvironment env;
  protected ChaosDatabase db;
  protected Toxiproxy toxiproxy;
  protected LedgerlineClient client;
  protected Map<String, HttpJson> simulators;
  protected HttpJson receiver;
  protected CorrectnessOracle oracle;

  @BeforeEach
  void connect() {
    env = ChaosEnvironment.shared();
    db = new ChaosDatabase(env);
    toxiproxy = new Toxiproxy(env.toxiproxyUrl());
    toxiproxy.reset();
    client =
        new LedgerlineClient(
            env.appUrl(ChaosEnvironment.APP_1),
            env.awaitTokens(ChaosEnvironment.APP_1, 1).getFirst());
    simulators =
        Map.of(
            "SIM-A",
                new HttpJson(
                    env.simulatorAdminUrl(ChaosEnvironment.SIMULATOR_A), Duration.ofSeconds(30)),
            "SIM-B",
                new HttpJson(
                    env.simulatorAdminUrl(ChaosEnvironment.SIMULATOR_B), Duration.ofSeconds(30)));
    receiver = new HttpJson(env.receiverUrl(), Duration.ofSeconds(10));
    oracle = new CorrectnessOracle(env, db, client, simulators, receiver);
  }

  @AfterEach
  void heal() {
    toxiproxy.reset();
    for (String service :
        List.of(
            ChaosEnvironment.POSTGRES,
            ChaosEnvironment.KAFKA,
            ChaosEnvironment.SCHEMA_REGISTRY,
            ChaosEnvironment.APP_1)) {
      String state =
          env.docker(
                  Duration.ofSeconds(30),
                  "inspect",
                  "-f",
                  "{{.State.Status}}",
                  ChaosEnvironment.container(service))
              .output()
              .trim();
      if (!state.equals("running")) {
        env.restart(service);
      }
    }
  }

  /** What a fault window did to a running workload. */
  protected record FaultRun(Workload workload, Map<String, Object> observations) {}

  /**
   * Runs the workload on {@code threads} threads, injects {@code fault} after a warm-up, keeps it
   * for {@code hold}, heals it, lets the workload run on briefly, then drains unresolved operations
   * with their original keys.
   */
  protected FaultRun runWithFault(
      long seed, int threads, Duration hold, Runnable fault, Runnable heal) {
    Workload w = workload(seed);
    AtomicBoolean stop = new AtomicBoolean();
    CompletableFuture<Integer> load =
        CompletableFuture.supplyAsync(() -> w.runUntil(stop::get, threads));
    ChaosEnvironment.sleep(Duration.ofSeconds(8));
    int before = w.operations().size();
    Instant injected = Instant.now();
    fault.run();
    ChaosEnvironment.sleep(hold);
    int duringFault = w.operations().size() - before;
    heal.run();
    Instant healed = Instant.now();
    long healthyAfter = timeToHealthy(Duration.ofMinutes(3));
    ChaosEnvironment.sleep(Duration.ofSeconds(8));
    stop.set(true);
    int total = load.join();
    int unresolvedBeforeDrain = w.pending().size();
    List<?> unresolved = w.drain(Duration.ofMinutes(4));
    Map<String, Object> o = new LinkedHashMap<>();
    o.put("faultSeconds", Duration.between(injected, healed).toSeconds());
    o.put("operationsStartedDuringFault", duringFault);
    o.put("operationsTotal", total);
    o.put("msFromHealToHealthy", healthyAfter);
    o.put("unresolvedWhenLoadStopped", unresolvedBeforeDrain);
    o.put("unresolvedAfterDrain", unresolved.size());
    o.put("operationsRetried", w.retried());
    o.put("outcomes", w.summary());
    return new FaultRun(w, o);
  }

  /** Milliseconds until the instance's health endpoint answers UP, or -1 on timeout. */
  protected long timeToHealthy(Duration timeout) {
    Instant start = Instant.now();
    Instant deadline = start.plus(timeout);
    while (Instant.now().isBefore(deadline)) {
      HttpJson.Response health = client.get("/actuator/health");
      if (health.ok() && "UP".equals(health.path("status").asString(""))) {
        return Duration.between(start, Instant.now()).toMillis();
      }
      ChaosEnvironment.sleep(Duration.ofMillis(250));
    }
    return -1;
  }

  protected static void awaitTrue(String what, BooleanSupplier condition, Duration timeout) {
    Instant deadline = Instant.now().plus(timeout);
    while (!condition.getAsBoolean()) {
      if (Instant.now().isAfter(deadline)) {
        throw new IllegalStateException(what + ": not reached within " + timeout);
      }
      ChaosEnvironment.sleep(Duration.ofMillis(200));
    }
  }

  protected OracleReport verifyAndObserve(String scenario, FaultRun run) {
    OracleReport report = verify(scenario, List.of(run.workload()));
    run.observations().forEach(report::observe);
    return report;
  }

  protected Workload workload(long seed) {
    Workload w = new Workload(client, simulators, env.callbackSecret(), seed);
    w.setUp();
    return w;
  }

  protected OracleReport verify(String scenario, List<Workload> workloads) {
    return oracle.verify(scenario, workloads, Duration.ofMinutes(6));
  }

  protected void assertRecovered(OracleReport report) {
    report.write(env.reportDirectory());
    assertThat(report.failures()).as(report.text()).isEmpty();
  }
}
