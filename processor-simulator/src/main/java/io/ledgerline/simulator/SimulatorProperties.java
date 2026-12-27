package io.ledgerline.simulator;

import java.net.InetAddress;
import java.nio.file.Path;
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
 * @param authorizationValidity how long an authorization stays capturable after it is created
 * @param settlementReportDirectory where generated settlement reports and their label files are
 *     also written; when absent they are only returned by the admin API
 * @param payoutStatusDirectory where generated payout status files and their label files are also
 *     written; when absent they are only returned by the admin API
 * @param bindAddress address both ports listen on; loopback unless set, so a container sets the
 *     wildcard address to be reachable from other containers
 */
@ConfigurationProperties("simulator")
public record SimulatorProperties(
    int port,
    int adminPort,
    long seed,
    boolean scenarioSelection,
    Duration timeoutAfterDelay,
    Duration lateArrivalDelay,
    Duration authorizationValidity,
    Path settlementReportDirectory,
    Path payoutStatusDirectory,
    InetAddress bindAddress) {

  public SimulatorProperties {
    if (timeoutAfterDelay == null) {
      timeoutAfterDelay = Duration.ofSeconds(10);
    }
    if (lateArrivalDelay == null) {
      lateArrivalDelay = Duration.ofSeconds(60);
    }
    if (bindAddress == null) {
      bindAddress = InetAddress.getLoopbackAddress();
    }
    if (authorizationValidity == null) {
      authorizationValidity = Duration.ofDays(7);
    }
    if (authorizationValidity.isNegative() || authorizationValidity.isZero()) {
      throw new IllegalArgumentException("authorization validity must be positive");
    }
  }
}
