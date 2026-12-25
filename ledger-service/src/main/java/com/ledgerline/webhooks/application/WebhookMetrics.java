package com.ledgerline.webhooks.application;

import com.ledgerline.webhooks.domain.DisabledReason;
import com.ledgerline.webhooks.domain.SendResult;
import com.ledgerline.webhooks.domain.WebhookEventType;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.DistributionSummary;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import java.time.Duration;
import java.util.Locale;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicLong;
import org.springframework.stereotype.Component;

/**
 * Webhook meters. Tags are bounded: event types, outcomes, status classes and reasons, never URLs,
 * merchants or endpoints.
 */
@Component
public class WebhookMetrics {

  private final MeterRegistry registry;
  private final AtomicLong dueBacklog = new AtomicLong();
  private final AtomicLong oldestDueMillis = new AtomicLong();
  private final DistributionSummary attempts;

  public WebhookMetrics(MeterRegistry registry) {
    this.registry = registry;
    Gauge.builder("ledger.webhooks.backlog.due", dueBacklog, AtomicLong::get)
        .description("Deliveries of enabled endpoints that are due for an attempt")
        .register(registry);
    Gauge.builder("ledger.webhooks.backlog.oldest.due.age", oldestDueMillis, v -> v.get() / 1000.0)
        .description("How long the oldest due delivery has been waiting, in seconds")
        .baseUnit("seconds")
        .register(registry);
    attempts =
        DistributionSummary.builder("ledger.webhooks.delivery.attempts")
            .description("Attempts a delivery took to reach a final state")
            .register(registry);
  }

  void created(WebhookEventType type) {
    Counter.builder("ledger.webhooks.deliveries.created")
        .tag("event_type", type.wireName())
        .register(registry)
        .increment();
  }

  /** A finished attempt; outcome is succeeded, retry, failed or canceled. */
  void attempt(WebhookEventType type, String outcome, SendResult result) {
    Counter.builder("ledger.webhooks.deliveries")
        .tag("event_type", type.wireName())
        .tag("outcome", outcome)
        .register(registry)
        .increment();
    Timer.builder("ledger.webhooks.delivery.latency")
        .tag("result", resultClass(result))
        .register(registry)
        .record(Math.max(0, result.latencyMs()), TimeUnit.MILLISECONDS);
  }

  void completed(int attemptCount) {
    attempts.record(attemptCount);
  }

  void disabled(DisabledReason reason) {
    Counter.builder("ledger.webhooks.endpoints.disabled")
        .tag("reason", reason.name().toLowerCase(Locale.ROOT))
        .register(registry)
        .increment();
  }

  /** A delivery claimed after its previous worker's lease expired: a send may be repeated. */
  void leaseExpired() {
    registry.counter("ledger.webhooks.lease.expirations").increment();
  }

  /** An attempt whose outcome arrived after its lease had passed to another worker. */
  void leaseLost() {
    registry.counter("ledger.webhooks.lease.lost").increment();
  }

  /** A delivery failed at claim time because its last attempt went unrecorded. */
  void exhaustedUnrecorded() {
    Counter.builder("ledger.webhooks.attempts.exhausted.unrecorded")
        .description("Deliveries failed without a request: last attempt sent but never recorded")
        .register(registry)
        .increment();
  }

  /** A URL refused at registration or an address refused at send time. */
  public void ssrfRejected(String stage, String reason) {
    Counter.builder("ledger.webhooks.ssrf.rejections")
        .tag("stage", stage)
        .tag("reason", reason.toLowerCase(Locale.ROOT))
        .register(registry)
        .increment();
  }

  public void redirect() {
    registry.counter("ledger.webhooks.redirects.refused").increment();
  }

  void backlog(long due, Duration oldest) {
    dueBacklog.set(due);
    oldestDueMillis.set(oldest.toMillis());
  }

  private static String resultClass(SendResult result) {
    return result.httpStatus().map(s -> (s / 100) + "xx").orElse("error");
  }
}
