package com.ledgerline.chaos.scenarios;

import com.ledgerline.chaos.oracle.OracleReport;
import com.ledgerline.chaos.workload.Workload;
import java.time.Duration;
import java.util.List;
import org.junit.jupiter.api.Test;

/** The workload and a full settlement cycle without faults: the oracle's reference run. */
class BaselineTest extends ChaosScenario {

  @Test
  void workloadWithoutFaultsSatisfiesTheOracle() {
    Workload w = workload(1);
    w.run(120, 6);
    w.drain(Duration.ofMinutes(2));
    Workload.CycleResult cycle = w.settlementCycle();
    OracleReport report = verify("baseline", List.of(w));
    report.observe("cycle", cycle);
    report.observe("operations", w.summary());
    assertRecovered(report);
  }
}
