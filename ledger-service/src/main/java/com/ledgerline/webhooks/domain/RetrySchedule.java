package com.ledgerline.webhooks.domain;

import java.time.Duration;
import java.util.List;
import java.util.Objects;
import java.util.Optional;
import java.util.function.DoubleSupplier;

/**
 * When a failed webhook attempt is retried. After the n-th failed attempt of a cycle the delivery
 * waits for the n-th delay, scaled by a random factor in [1 - jitter, 1 + jitter] so that retries
 * of many deliveries spread out. When the delays are used up the delivery has failed.
 *
 * @param delays wait after the first, second, ... failed attempt
 * @param jitter relative spread of each delay, from 0 to 0.5
 */
public record RetrySchedule(List<Duration> delays, double jitter) {

  public RetrySchedule {
    delays = List.copyOf(delays);
    if (delays.isEmpty() || delays.size() > 32) {
      throw new IllegalArgumentException("a retry schedule has 1 to 32 delays");
    }
    for (Duration d : delays) {
      Objects.requireNonNull(d, "delay");
      if (d.isNegative() || d.isZero()) {
        throw new IllegalArgumentException("retry delays must be positive: " + d);
      }
    }
    if (!(jitter >= 0 && jitter <= 0.5)) {
      throw new IllegalArgumentException("jitter must be between 0 and 0.5");
    }
  }

  /** The default schedule: 1 m, 5 m, 30 m, 2 h, 6 h, 12 h, 24 h, 24 h, with 20% jitter. */
  public static RetrySchedule standard() {
    return new RetrySchedule(
        List.of(
            Duration.ofMinutes(1),
            Duration.ofMinutes(5),
            Duration.ofMinutes(30),
            Duration.ofHours(2),
            Duration.ofHours(6),
            Duration.ofHours(12),
            Duration.ofHours(24),
            Duration.ofHours(24)),
        0.2);
  }

  /** Attempts in one cycle: the first one plus one per delay. */
  public int maxAttempts() {
    return delays.size() + 1;
  }

  /**
   * The wait before the next attempt after {@code failedAttempts} failed attempts of the current
   * cycle, or empty when the delivery has no attempt left.
   *
   * @param random a source of numbers in [0, 1)
   */
  public Optional<Duration> next(int failedAttempts, DoubleSupplier random) {
    if (failedAttempts < 1) {
      throw new IllegalArgumentException("at least one attempt has failed");
    }
    if (failedAttempts > delays.size()) {
      return Optional.empty();
    }
    Duration base = delays.get(failedAttempts - 1);
    double factor = 1 - jitter + 2 * jitter * random.getAsDouble();
    long millis = Math.max(1, Math.round(base.toMillis() * factor));
    return Optional.of(Duration.ofMillis(millis));
  }

  /** The longest total wait of a cycle, with every delay at its upper jitter bound. */
  public Duration longestCycle() {
    long total = 0;
    for (Duration d : delays) {
      total = Math.addExact(total, Math.round(d.toMillis() * (1 + jitter)));
    }
    return Duration.ofMillis(total);
  }
}
