package com.ledgerline.reconciliation.application;

import com.ledgerline.reconciliation.persistence.BreakRepository;
import com.ledgerline.reconciliation.persistence.InboundFileRepository;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.MultiGauge;
import io.micrometer.core.instrument.Tags;
import java.time.Clock;
import java.util.concurrent.atomic.AtomicLong;
import org.springframework.stereotype.Component;

/**
 * Reconciliation meters. Tags are bounded: file kinds, statuses, break kinds, resolutions, age
 * buckets and currencies, never ledgers, files or lines.
 */
@Component
public class ReconciliationMetrics {

  private final MeterRegistry registry;
  private final MultiGauge files;
  private final MultiGauge openBreaks;
  private final AtomicLong unmatchedCash = new AtomicLong();

  ReconciliationMetrics(MeterRegistry registry) {
    this.registry = registry;
    this.files =
        MultiGauge.builder("ledger.reconciliation.files")
            .description("Inbound files by kind and status")
            .register(registry);
    this.openBreaks =
        MultiGauge.builder("ledger.reconciliation.breaks.open")
            .description("Open reconciliation breaks by kind and age bucket")
            .register(registry);
    Gauge.builder("ledger.reconciliation.unmatched.cash.minor", unmatchedCash, AtomicLong::get)
        .description(
            "Absolute sum, in minor units across currencies, of the bank statement lines in open"
                + " breaks at the last refresh")
        .register(registry);
  }

  void refresh(InboundFileRepository fileRepository, BreakRepository breaks, Clock clock) {
    files.register(
        fileRepository.countsByKindAndStatus().stream()
            .map(c -> MultiGauge.Row.of(Tags.of("kind", c.kind(), "status", c.status()), c.count()))
            .toList(),
        true);
    openBreaks.register(
        breaks.openByKindAndAge(clock.instant()).stream()
            .map(c -> MultiGauge.Row.of(Tags.of("kind", c.kind(), "age", c.ageBucket()), c.count()))
            .toList(),
        true);
  }

  void unmatchedCash(long absoluteMinor) {
    unmatchedCash.set(absoluteMinor);
  }

  void fileFinished(String kind, String status) {
    Counter.builder("ledger.reconciliation.files.finished")
        .tag("kind", kind)
        .tag("status", status)
        .register(registry)
        .increment();
  }

  void linesMatched(String kind, long count) {
    Counter.builder("ledger.reconciliation.lines.matched")
        .tag("kind", kind)
        .register(registry)
        .increment(count);
  }

  void breakOpened(String kind) {
    Counter.builder("ledger.reconciliation.breaks.opened")
        .tag("kind", kind)
        .register(registry)
        .increment();
  }

  void breakResolved(String kind, String resolution) {
    Counter.builder("ledger.reconciliation.breaks.resolved")
        .tag("kind", kind)
        .tag("resolution", resolution)
        .register(registry)
        .increment();
  }

  void cashPosted(String kind, String currency) {
    Counter.builder("ledger.reconciliation.cash.postings")
        .tag("kind", kind)
        .tag("currency", currency)
        .register(registry)
        .increment();
  }

  void jobFinished(String status) {
    Counter.builder("ledger.reconciliation.job.executions")
        .tag("status", status)
        .register(registry)
        .increment();
  }
}
