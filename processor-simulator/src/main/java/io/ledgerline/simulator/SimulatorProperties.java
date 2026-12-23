package io.ledgerline.simulator;

import java.time.Duration;
import org.springframework.boot.context.properties.ConfigurationProperties;

/**
 * Startup configuration of a simulator instance.
 *
 * @param port API port; 0 picks a free port
 * @param adminPort admin port, separate so the API can refuse connections while admin stays up
 * @param seed seed of the random generator behind failure rates and references
 * @param scenarioSelection whether card tokens of the form {@code tok_sim_<operation>_<mode>}
 *     select a fault for one request; for tests only, off by default
 * @param timeoutAfterDelay how long a {@link FaultMode#TIMEOUT_AFTER} answer is held back
 * @param lateArrivalDelay how long a {@link FaultMode#LATE_ARRIVAL} request is held before
 *     processing
 */
@ConfigurationProperties("simulator")
public record SimulatorProperties(
    int port,
    int adminPort,
    long seed,
    boolean scenarioSelection,
    Duration timeoutAfterDelay,
    Duration lateArrivalDelay) {

  public SimulatorProperties {
    if (timeoutAfterDelay == null) {
      timeoutAfterDelay = Duration.ofSeconds(10);
    }
    if (lateArrivalDelay == null) {
      lateArrivalDelay = Duration.ofSeconds(60);
    }
  }
}
