package com.ledgerline.chaos.scenarios;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.chaos.oracle.OracleReport;
import com.ledgerline.chaos.workload.Workload;
import java.time.Duration;
import java.util.List;
import org.junit.jupiter.api.Test;

/**
 * The workload and a full settlement cycle without faults: the oracle's reference run. After the
 * default mix it runs a payment-heavy mix at a fixed rate.
 */
class BaselineTest extends ChaosScenario {

  @Test
  void workloadWithoutFaultsSatisfiesTheOracle() {
    Workload w = workload(1);
    w.run(120, 6);
    int paced =
        w.withMix(new Workload.Mix(0, 40, 20, 10, 20, 0, 10))
            .runAtRate(10, Duration.ofSeconds(12), 6);
    w.drain(Duration.ofMinutes(2));
    Workload.CycleResult cycle = w.settlementCycle();
    OracleReport report = verify("baseline", List.of(w));
    report.observe("cycle", cycle);
    report.observe("operations", w.summary());
    report.observe("operationsAtTenPerSecondFor12s", paced);
    assertThat(paced).as("operations started by the fixed-rate run").isBetween(60, 120);
    assertRecovered(report);
  }
}
