package com.ledgerline.payments.application;

import com.ledgerline.payments.domain.ReviewSeverity;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.EnumMap;
import java.util.Map;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

/**
 * Exports the number of open review items by severity as the gauge {@code ledger.review.items}
 * (Prometheus {@code ledger_review_items{severity}}). The counts come from one query, reused for
 * {@code ledgerline.review-items.cache} so that a scrape of all three severities costs one round
 * trip.
 */
@Component
public class ReviewItemsMonitor {

  private final PaymentConsistencyReader reader;
  private final Clock clock;
  private final Duration cache;
  private Map<ReviewSeverity, Long> counts = new EnumMap<>(ReviewSeverity.class);
  private Instant countedAt = Instant.MIN;

  ReviewItemsMonitor(
      PaymentConsistencyReader reader,
      Clock clock,
      MeterRegistry registry,
      @Value("${ledgerline.review-items.cache:15s}") Duration cache) {
    this.reader = reader;
    this.clock = clock;
    this.cache = cache;
    for (ReviewSeverity severity : ReviewSeverity.values()) {
      Gauge.builder("ledger.review.items", this, m -> m.count(severity))
          .description("Open review items: conditions that need a person, never violations")
          .tag("severity", severity.name())
          .register(registry);
    }
  }

  /** The current number of open review items of a severity. */
  public synchronized long count(ReviewSeverity severity) {
    Instant now = clock.instant();
    if (now.isAfter(countedAt.plus(cache))) {
      counts = new EnumMap<>(reader.reviewItemCounts());
      countedAt = now;
    }
    return counts.getOrDefault(severity, 0L);
  }
}
