package com.ledgerline.payments.adapter;

import io.github.resilience4j.circuitbreaker.CircuitBreakerConfig;
import java.time.Duration;

/**
 * Thresholds of one kind of processor circuit breaker.
 *
 * @param failureRateThreshold percentage of failed calls in the window that opens the circuit
 * @param slidingWindowSize number of most recent calls considered
 * @param minimumCalls calls needed before the failure rate is evaluated
 * @param waitInOpen how long the circuit stays open before letting trial calls through
 * @param halfOpenCalls trial calls allowed while half open
 */
public record BreakerSettings(
    float failureRateThreshold,
    int slidingWindowSize,
    int minimumCalls,
    Duration waitInOpen,
    int halfOpenCalls) {

  public BreakerSettings {
    if (failureRateThreshold <= 0 || failureRateThreshold > 100) {
      throw new IllegalArgumentException("failure-rate-threshold must be in (0, 100]");
    }
    if (slidingWindowSize < 1 || minimumCalls < 1 || halfOpenCalls < 1) {
      throw new IllegalArgumentException("circuit breaker call counts must be positive");
    }
    if (waitInOpen == null || waitInOpen.isNegative() || waitInOpen.isZero()) {
      throw new IllegalArgumentException("wait-in-open must be positive");
    }
  }

  CircuitBreakerConfig toConfig() {
    return CircuitBreakerConfig.custom()
        .failureRateThreshold(failureRateThreshold)
        .slidingWindowType(CircuitBreakerConfig.SlidingWindowType.COUNT_BASED)
        .slidingWindowSize(slidingWindowSize)
        .minimumNumberOfCalls(minimumCalls)
        .waitDurationInOpenState(waitInOpen)
        .permittedNumberOfCallsInHalfOpenState(halfOpenCalls)
        .automaticTransitionFromOpenToHalfOpenEnabled(true)
        .build();
  }
}
