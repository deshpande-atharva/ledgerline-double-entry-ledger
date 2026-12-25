package com.ledgerline.webhooks.domain;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.Duration;
import java.util.List;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;
import net.jqwik.api.constraints.Size;

/**
 * Drives deliveries through random sequences of claims, attempt outcomes, lease expiries, endpoint
 * disabling and manual redeliveries, applying the same decision the dispatcher uses, and checks
 * that every step is an allowed transition, that SUCCEEDED is final, and that a cycle never makes
 * more attempts than the schedule allows.
 */
class DeliveryStateMachineProperties {

  private static final RetrySchedule SCHEDULE =
      new RetrySchedule(
          List.of(Duration.ofMillis(1), Duration.ofMillis(2), Duration.ofMillis(3)), 0);

  sealed interface Step {}

  record Attempt(int httpStatus, boolean error) implements Step {}

  record LeaseExpires() implements Step {}

  record Disable() implements Step {}

  record Enable() implements Step {}

  record Redeliver() implements Step {}

  @Provide
  Arbitrary<Step> steps() {
    Arbitrary<Step> attempt =
        Arbitraries.oneOf(
                Arbitraries.of(200, 201, 204, 301, 400, 404, 410, 429, 500, 503),
                Arbitraries.just(0))
            .map(s -> (Step) new Attempt(s, s == 0));
    return Arbitraries.frequencyOf(
        net.jqwik.api.Tuple.of(8, attempt),
        net.jqwik.api.Tuple.of(1, Arbitraries.just(new LeaseExpires())),
        net.jqwik.api.Tuple.of(1, Arbitraries.just(new Disable())),
        net.jqwik.api.Tuple.of(1, Arbitraries.just(new Enable())),
        net.jqwik.api.Tuple.of(2, Arbitraries.just(new Redeliver())));
  }

  @Property(tries = 500)
  void deliveriesFollowTheStateMachine(
      @ForAll @Size(max = 60) List<@net.jqwik.api.From("steps") Step> steps) {
    DeliveryStatus status = DeliveryStatus.PENDING;
    boolean enabled = true;
    int cycleAttempts = 0;
    boolean everSucceeded = false;
    for (Step step : steps) {
      DeliveryStatus next = status;
      boolean throughAnAttempt = step instanceof Attempt || step instanceof LeaseExpires;
      switch (step) {
        case Attempt a -> {
          if (status != DeliveryStatus.PENDING || !enabled) {
            continue;
          }
          next = DeliveryStatus.DELIVERING;
          assertThat(status.canMoveTo(next)).isTrue();
          cycleAttempts++;
          assertThat(cycleAttempts).isLessThanOrEqualTo(SCHEDULE.maxAttempts());
          SendResult result =
              a.error()
                  ? SendResult.error("TIMEOUT", 1)
                  : SendResult.response(a.httpStatus(), null, 1);
          DeliveryOutcome outcome =
              DeliveryOutcome.decide(result, cycleAttempts, enabled, SCHEDULE, () -> 0.5);
          assertThat(next.canMoveTo(outcome.status())).isTrue();
          next = outcome.status();
          if (outcome.disableEndpoint()) {
            enabled = false;
          }
        }
        case LeaseExpires l -> {
          if (status != DeliveryStatus.PENDING || !enabled) {
            continue;
          }
          assertThat(DeliveryStatus.DELIVERING.canMoveTo(DeliveryStatus.DELIVERING)).isTrue();
          cycleAttempts++;
          next = DeliveryStatus.DELIVERING;
          DeliveryOutcome outcome =
              DeliveryOutcome.decide(
                  SendResult.error("TIMEOUT", 1), cycleAttempts, enabled, SCHEDULE, () -> 0.5);
          next = outcome.status();
        }
        case Disable d -> {
          enabled = false;
          if (status == DeliveryStatus.PENDING) {
            next = DeliveryStatus.CANCELED;
          }
        }
        case Enable e -> enabled = true;
        case Redeliver r -> {
          if (!status.redeliverable() || !enabled) {
            continue;
          }
          next = DeliveryStatus.PENDING;
          cycleAttempts = 0;
        }
      }
      if (next != status && !throughAnAttempt) {
        assertThat(status.canMoveTo(next)).as("%s -> %s", status, next).isTrue();
      }
      if (everSucceeded) {
        assertThat(next).isEqualTo(DeliveryStatus.SUCCEEDED);
      }
      everSucceeded |= next == DeliveryStatus.SUCCEEDED;
      status = next;
    }
    if (status == DeliveryStatus.SUCCEEDED) {
      assertThat(status.complete()).isTrue();
      assertThat(status.redeliverable()).isFalse();
    }
  }
}
