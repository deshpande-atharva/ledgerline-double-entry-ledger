package com.ledgerline.settlement.application;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import java.time.Duration;
import java.util.concurrent.atomic.AtomicLong;
import org.springframework.stereotype.Component;

/**
 * Settlement meters. Tags are bounded: integration codes, currencies, statuses and outcomes, never
 * ledgers, batches or payments.
 */
@Component
public class SettlementMetrics {

  private final MeterRegistry registry;
  private final AtomicLong overdueItems = new AtomicLong();

  SettlementMetrics(MeterRegistry registry) {
    this.registry = registry;
    Gauge.builder("ledger.settlement.items.overdue", overdueItems, AtomicLong::get)
        .description(
            "Captured or refunded card items unassigned past their settlement date by more than"
                + " the overdue threshold")
        .register(registry);
  }

  void itemsAssigned(String integration, String currency, int items, int late) {
    Counter.builder("ledger.settlement.items.assigned")
        .tag("integration", integration)
        .tag("currency", currency)
        .register(registry)
        .increment(items);
    if (late > 0) {
      Counter.builder("ledger.settlement.items.late")
          .tag("integration", integration)
          .tag("currency", currency)
          .register(registry)
          .increment(late);
    }
  }

  /** Items left unassigned because their batch was no longer open. */
  void itemsDeferred(String integration, String currency, int items) {
    Counter.builder("ledger.settlement.items.deferred")
        .tag("integration", integration)
        .tag("currency", currency)
        .register(registry)
        .increment(items);
  }

  void batchClosed(String integration, String currency, Duration duration) {
    Timer.builder("ledger.settlement.batch.close.duration")
        .tag("integration", integration)
        .tag("currency", currency)
        .register(registry)
        .record(duration);
  }

  void jobFinished(String status) {
    Counter.builder("ledger.settlement.job.executions")
        .tag("status", status)
        .register(registry)
        .increment();
  }

  void overdue(long count) {
    overdueItems.set(count);
  }
}
