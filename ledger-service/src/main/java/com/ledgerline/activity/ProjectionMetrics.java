package com.ledgerline.activity;

import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

/**
 * Exports the merchant activity projection's progress: {@code ledger.projection.lag} (payment
 * events published but not yet consumed by the active version) and {@code ledger.projection.parked}
 * (events held for an earlier version of their payment), tagged with the projection name. Both come
 * from one status read, reused for {@code ledgerline.events.backlog-cache}.
 */
@Component
class ProjectionMetrics {

  private final MerchantActivityService service;
  private final Clock clock;
  private final Duration cache;
  private ProjectionStatus status;
  private Instant readAt = Instant.MIN;

  ProjectionMetrics(
      MerchantActivityService service,
      Clock clock,
      MeterRegistry registry,
      @Value("${ledgerline.events.backlog-cache:5s}") Duration cache) {
    this.service = service;
    this.clock = clock;
    this.cache = cache;
    Gauge.builder("ledger.projection.lag", this, m -> m.read().lagEvents())
        .description("Events published but not yet applied by the active projection version")
        .tag("projection", MerchantActivityRepository.PROJECTION)
        .register(registry);
    Gauge.builder("ledger.projection.parked", this, m -> m.read().parkedEvents())
        .description("Events the active projection version holds for an earlier version")
        .tag("projection", MerchantActivityRepository.PROJECTION)
        .register(registry);
  }

  private synchronized ProjectionStatus read() {
    Instant now = clock.instant();
    if (status == null || now.isAfter(readAt.plus(cache))) {
      status = service.status();
      readAt = now;
    }
    return status;
  }
}
