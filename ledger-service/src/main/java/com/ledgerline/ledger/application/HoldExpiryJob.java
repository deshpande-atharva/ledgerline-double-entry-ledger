package com.ledgerline.ledger.application;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import java.time.Clock;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnBooleanProperty;
import org.springframework.context.annotation.Configuration;
import org.springframework.scheduling.annotation.EnableScheduling;
import org.springframework.scheduling.annotation.Scheduled;

/**
 * Expires authorized holds past their expiry time, in bounded batches, when {@code
 * ledgerline.holds.expiry.enabled}. Each batch is one database transaction that skips holds locked
 * by a concurrent capture, release or expiry, so several instances of this job, and concurrent hold
 * operations, never block one another or double-close a hold.
 */
@Configuration(proxyBeanMethods = false)
@EnableScheduling
@ConditionalOnBooleanProperty("ledgerline.holds.expiry.enabled")
class HoldExpiryJob {

  private static final Logger log = LoggerFactory.getLogger(HoldExpiryJob.class);

  private final HoldService holds;
  private final Clock clock;
  private final int batchSize;
  private final int maxBatches;
  private final Counter expired;

  HoldExpiryJob(
      HoldService holds,
      Clock clock,
      MeterRegistry registry,
      @Value("${ledgerline.holds.expiry.batch-size:100}") int batchSize,
      @Value("${ledgerline.holds.expiry.max-batches-per-run:50}") int maxBatches) {
    if (batchSize < 1 || maxBatches < 1) {
      throw new IllegalArgumentException("batch-size and max-batches-per-run must be positive");
    }
    this.holds = holds;
    this.clock = clock;
    this.batchSize = batchSize;
    this.maxBatches = maxBatches;
    this.expired =
        Counter.builder("ledger.holds.expired")
            .description("Holds expired by the expiry job")
            .register(registry);
  }

  @Scheduled(
      initialDelayString = "${ledgerline.holds.expiry.initial-delay:PT30S}",
      fixedDelayString = "${ledgerline.holds.expiry.interval:PT1M}")
  void expireDueHolds() {
    try {
      for (int batch = 0; batch < maxBatches; batch++) {
        int count = holds.expireDue(clock.instant(), batchSize);
        expired.increment(count);
        if (count < batchSize) {
          return;
        }
      }
    } catch (RuntimeException e) {
      log.error("Hold expiry did not complete; the next run retries", e);
    }
  }
}
