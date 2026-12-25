package com.ledgerline.webhooks.domain;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.Duration;
import org.junit.jupiter.api.Test;

class DeliveryOutcomeTest {

  private static final RetrySchedule SCHEDULE = RetrySchedule.standard();

  @Test
  void a2xxSucceeds() {
    DeliveryOutcome o = decide(SendResult.response(204, null, 10), 1, true);
    assertThat(o.status()).isEqualTo(DeliveryStatus.SUCCEEDED);
    assertThat(o.disableEndpoint()).isFalse();
  }

  @Test
  void goneFailsAndDisablesTheEndpoint() {
    DeliveryOutcome o = decide(SendResult.response(410, "gone", 10), 1, true);
    assertThat(o.status()).isEqualTo(DeliveryStatus.FAILED);
    assertThat(o.disableEndpoint()).isTrue();
  }

  @Test
  void otherFailuresAreRetriedUntilTheScheduleIsUsedUp() {
    for (SendResult failure :
        new SendResult[] {
          SendResult.response(500, null, 10),
          SendResult.response(404, null, 10),
          SendResult.response(302, null, 10),
          SendResult.error("TIMEOUT", 10_000),
          SendResult.error("CONNECTION_REFUSED", 3)
        }) {
      DeliveryOutcome first = decide(failure, 1, true);
      assertThat(first.status()).isEqualTo(DeliveryStatus.PENDING);
      assertThat(first.retryAfter()).contains(Duration.ofMinutes(1));
      assertThat(decide(failure, SCHEDULE.maxAttempts(), true).status())
          .isEqualTo(DeliveryStatus.FAILED);
    }
  }

  @Test
  void aFailureForADisabledEndpointCancels() {
    assertThat(decide(SendResult.response(500, null, 1), 1, false).status())
        .isEqualTo(DeliveryStatus.CANCELED);
    assertThat(decide(SendResult.response(200, null, 1), 1, false).status())
        .isEqualTo(DeliveryStatus.SUCCEEDED);
  }

  private static DeliveryOutcome decide(SendResult result, int cycleAttempts, boolean enabled) {
    return DeliveryOutcome.decide(result, cycleAttempts, enabled, SCHEDULE, () -> 0.5);
  }
}
