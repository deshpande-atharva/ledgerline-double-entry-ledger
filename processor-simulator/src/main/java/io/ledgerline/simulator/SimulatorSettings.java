package io.ledgerline.simulator;

/**
 * Failure rates and latency of a simulator instance. Rates are probabilities in [0, 1] drawn in the
 * order listed from the instance's seeded random generator; decline rates apply to authorizations
 * only. With {@code duplicateProtection} off, a repeated idempotency key is processed again instead
 * of answered from the recorded result.
 */
public record SimulatorSettings(
    double declineRate,
    double insufficientFundsRate,
    double errorBeforeRate,
    double errorAfterRate,
    double timeoutAfterRate,
    double dropAfterRate,
    long latencyMinMillis,
    long latencyMaxMillis,
    boolean duplicateProtection) {

  public static final SimulatorSettings DEFAULT =
      new SimulatorSettings(0, 0, 0, 0, 0, 0, 0, 0, true);

  public SimulatorSettings {
    for (double rate :
        new double[] {
          declineRate,
          insufficientFundsRate,
          errorBeforeRate,
          errorAfterRate,
          timeoutAfterRate,
          dropAfterRate
        }) {
      if (rate < 0 || rate > 1) {
        throw new IllegalArgumentException("rates must be between 0 and 1");
      }
    }
    if (latencyMinMillis < 0 || latencyMaxMillis < latencyMinMillis) {
      throw new IllegalArgumentException("latency range is invalid");
    }
  }

  public SimulatorSettings withDuplicateProtection(boolean enabled) {
    return new SimulatorSettings(
        declineRate,
        insufficientFundsRate,
        errorBeforeRate,
        errorAfterRate,
        timeoutAfterRate,
        dropAfterRate,
        latencyMinMillis,
        latencyMaxMillis,
        enabled);
  }
}
