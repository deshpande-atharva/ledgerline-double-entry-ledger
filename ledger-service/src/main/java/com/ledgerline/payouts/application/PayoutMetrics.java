package com.ledgerline.payouts.application;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import java.util.concurrent.atomic.AtomicLong;
import org.springframework.stereotype.Component;

/**
 * Payout meters. Tags are bounded: currencies, outcomes, reasons and statuses, never ledgers,
 * merchants or payouts.
 */
@Component
public class PayoutMetrics {

  private final MeterRegistry registry;
  private final AtomicLong submittedOverdue = new AtomicLong();
  private final AtomicLong eligibleOverdue = new AtomicLong();

  PayoutMetrics(MeterRegistry registry) {
    this.registry = registry;
    Gauge.builder("ledger.payouts.submitted.overdue", submittedOverdue, AtomicLong::get)
        .description("Payouts SUBMITTED for longer than the overdue threshold without an outcome")
        .register(registry);
    Gauge.builder("ledger.payouts.eligible.overdue", eligibleOverdue, AtomicLong::get)
        .description(
            "Enabled merchants with payable items waiting past the payout date that should have"
                + " paid them by more than the overdue threshold")
        .register(registry);
  }

  void created(String currency, long amountMinor) {
    Counter.builder("ledger.payouts.created")
        .tag("currency", currency)
        .register(registry)
        .increment();
    Counter.builder("ledger.payouts.created.amount.minor")
        .tag("currency", currency)
        .register(registry)
        .increment(amountMinor);
  }

  /** A merchant due on a payout date that received no payout, by reason. */
  void carriedForward(String currency, String reason) {
    Counter.builder("ledger.payouts.carried.forward")
        .tag("currency", currency)
        .tag("reason", reason)
        .register(registry)
        .increment();
  }

  void returned(String currency, String reason) {
    Counter.builder("ledger.payouts.returned")
        .tag("currency", currency)
        .tag("reason", reason)
        .register(registry)
        .increment();
  }

  void transition(String status) {
    Counter.builder("ledger.payouts.transitions")
        .tag("status", status)
        .register(registry)
        .increment();
  }

  void fileWritten(String currency) {
    Counter.builder("ledger.payouts.files")
        .tag("currency", currency)
        .register(registry)
        .increment();
  }

  void jobFinished(String job, String status) {
    Counter.builder("ledger.payouts.job.executions")
        .tag("job", job)
        .tag("status", status)
        .register(registry)
        .increment();
  }

  void submittedOverdue(long count) {
    submittedOverdue.set(count);
  }

  void eligibleOverdue(long count) {
    eligibleOverdue.set(count);
  }
}
