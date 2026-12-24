package com.ledgerline.payments.application;

import com.ledgerline.payments.domain.CallbackStatus;
import com.ledgerline.payments.domain.PaymentMethod;
import com.ledgerline.payments.domain.PaymentOperation;
import com.ledgerline.payments.domain.PaymentStatus;
import com.ledgerline.payments.domain.ProcessorResult;
import com.ledgerline.payments.domain.RefundStatus;
import com.ledgerline.payments.persistence.PaymentRepository;
import com.ledgerline.payments.persistence.RefundRepository;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import java.time.Clock;
import java.time.Duration;
import java.util.concurrent.TimeUnit;
import org.springframework.stereotype.Component;

/**
 * Payment metrics. Tags are bounded: payment method and status, operation, outcome class, processor
 * code (one per configured processor) and resolution result; never payment or key identifiers.
 */
@Component
public class PaymentMetrics {

  private final MeterRegistry registry;

  PaymentMetrics(
      MeterRegistry registry, PaymentRepository payments, RefundRepository refunds, Clock clock) {
    this.registry = registry;
    Gauge.builder("ledger.payments.refunds.unknown", refunds, RefundRepository::unknownCount)
        .description("Refunds whose processor outcome is unknown")
        .register(registry);
    Gauge.builder("ledger.payments.unknown", payments, p -> p.unknownSummary().count())
        .description("Payments whose last processor outcome is unknown")
        .register(registry);
    Gauge.builder(
            "ledger.payments.unknown.oldest.age",
            payments,
            p ->
                p.unknownSummary()
                    .oldestSince()
                    .map(since -> (double) Duration.between(since, clock.instant()).toSeconds())
                    .orElse(0.0))
        .baseUnit("seconds")
        .description("Time since the oldest payment with an unknown outcome last changed")
        .register(registry);
  }

  void status(PaymentMethod method, PaymentStatus status) {
    Counter.builder("ledger.payments.outcomes")
        .description("Payment status changes, by method and resulting status")
        .tag("method", method.name())
        .tag("status", status.name())
        .register(registry)
        .increment();
  }

  void refund(PaymentMethod method, RefundStatus status) {
    Counter.builder("ledger.payments.refunds")
        .description("Refund status changes, by payment method and resulting refund status")
        .tag("method", method.name())
        .tag("status", status.name())
        .register(registry)
        .increment();
  }

  void processorCall(
      String processorCode, PaymentOperation operation, String kind, ProcessorResult result) {
    Timer.builder("ledger.payments.processor.calls")
        .description("Processor requests, by processor, operation, request kind and outcome class")
        .tag("processor", processorCode)
        .tag("operation", operation.name())
        .tag("kind", kind)
        .tag("outcome", result.outcome().name())
        .register(registry)
        .record(result.latencyMillis(), TimeUnit.MILLISECONDS);
  }

  void resolution(String result) {
    Counter.builder("ledger.payments.resolutions")
        .description("Attempts to resolve unknown payment outcomes, by result")
        .tag("result", result)
        .register(registry)
        .increment();
  }

  /** A received callback's processing result; processor codes are those with a secret. */
  void callback(String processorCode, CallbackStatus status) {
    Counter.builder("ledger.payments.callbacks")
        .description("Signed processor callbacks received, by processor and processing result")
        .tag("processor", processorCode)
        .tag("status", status.name())
        .register(registry)
        .increment();
  }

  /** A callback refused before it was stored, by reason. */
  public void callbackRejected(String reason) {
    Counter.builder("ledger.payments.callbacks.rejected")
        .description("Processor callbacks refused before storage, by reason")
        .tag("reason", reason)
        .register(registry)
        .increment();
  }

  void recovered(int count) {
    Counter.builder("ledger.payments.recovered")
        .description("Pending processor attempts presumed interrupted and moved to unknown")
        .register(registry)
        .increment(count);
  }
}
