package com.ledgerline.outbox;

import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

/**
 * Exports the outbox backlog: {@code ledger.outbox.backlog} (unpublished rows) and {@code
 * ledger.outbox.oldest.age} (seconds since the oldest unpublished row was written). Both come from
 * one query, reused for {@code ledgerline.events.backlog-cache}.
 */
@Component
class OutboxMetrics {

  private final OutboxRepository outbox;
  private final Clock clock;
  private final Duration cache;
  private OutboxRepository.Backlog backlog = new OutboxRepository.Backlog(0, null);
  private Instant readAt = Instant.MIN;

  OutboxMetrics(
      OutboxRepository outbox,
      Clock clock,
      MeterRegistry registry,
      @Value("${ledgerline.events.backlog-cache:5s}") Duration cache) {
    this.outbox = outbox;
    this.clock = clock;
    this.cache = cache;
    Gauge.builder("ledger.outbox.backlog", this, m -> m.read().count())
        .description("Outbox events not yet published")
        .register(registry);
    Gauge.builder("ledger.outbox.oldest.age", this, OutboxMetrics::oldestAgeSeconds)
        .description("Seconds since the oldest unpublished outbox event was written")
        .baseUnit("seconds")
        .register(registry);
  }

  private double oldestAgeSeconds() {
    Instant oldest = read().oldestCreatedAt();
    return oldest == null ? 0 : Duration.between(oldest, clock.instant()).toMillis() / 1000.0;
  }

  private synchronized OutboxRepository.Backlog read() {
    Instant now = clock.instant();
    if (now.isAfter(readAt.plus(cache))) {
      backlog = outbox.backlog();
      readAt = now;
    }
    return backlog;
  }
}
