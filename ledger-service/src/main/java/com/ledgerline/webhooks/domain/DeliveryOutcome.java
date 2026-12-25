package com.ledgerline.webhooks.domain;

import java.time.Duration;
import java.util.Optional;
import java.util.function.DoubleSupplier;

/**
 * What a finished attempt does to its delivery: success, a retry after a wait, a final failure, or
 * (for 410 Gone) a final failure that also disables the endpoint. A delivery whose endpoint was
 * disabled meanwhile is canceled instead of retried.
 */
public record DeliveryOutcome(
    DeliveryStatus status, Optional<Duration> retryAfter, boolean disableEndpoint) {

  public static DeliveryOutcome decide(
      SendResult result,
      int cycleAttempts,
      boolean endpointEnabled,
      RetrySchedule schedule,
      DoubleSupplier random) {
    if (result.succeeded()) {
      return new DeliveryOutcome(DeliveryStatus.SUCCEEDED, Optional.empty(), false);
    }
    if (result.gone()) {
      return new DeliveryOutcome(DeliveryStatus.FAILED, Optional.empty(), endpointEnabled);
    }
    if (!endpointEnabled) {
      return new DeliveryOutcome(DeliveryStatus.CANCELED, Optional.empty(), false);
    }
    Optional<Duration> wait = schedule.next(cycleAttempts, random);
    return wait.map(d -> new DeliveryOutcome(DeliveryStatus.PENDING, Optional.of(d), false))
        .orElseGet(() -> new DeliveryOutcome(DeliveryStatus.FAILED, Optional.empty(), false));
  }
}
