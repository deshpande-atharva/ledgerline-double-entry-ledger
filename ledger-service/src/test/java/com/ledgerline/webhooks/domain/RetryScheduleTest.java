package com.ledgerline.webhooks.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.time.Duration;
import java.util.List;
import org.junit.jupiter.api.Test;

class RetryScheduleTest {

  @Test
  void theStandardScheduleSpansAboutThreeDays() {
    RetrySchedule schedule = RetrySchedule.standard();
    assertThat(schedule.maxAttempts()).isEqualTo(9);
    assertThat(schedule.next(1, () -> 0.5)).contains(Duration.ofMinutes(1));
    assertThat(schedule.next(4, () -> 0.5)).contains(Duration.ofHours(2));
    assertThat(schedule.next(7, () -> 0.5)).contains(Duration.ofHours(24));
    assertThat(schedule.next(8, () -> 0.5)).contains(Duration.ofHours(24));
    assertThat(schedule.next(9, () -> 0.5)).isEmpty();
    Duration nominal = Duration.ofMinutes(1 + 5 + 30).plusHours(2 + 6 + 12 + 24 + 24);
    assertThat(nominal).isBetween(Duration.ofHours(68), Duration.ofHours(69));
    assertThat(schedule.longestCycle()).isBetween(Duration.ofHours(82), Duration.ofHours(83));
  }

  @Test
  void jitterStaysWithinItsBounds() {
    RetrySchedule schedule = new RetrySchedule(List.of(Duration.ofSeconds(100)), 0.2);
    assertThat(schedule.next(1, () -> 0.0)).contains(Duration.ofSeconds(80));
    assertThat(schedule.next(1, () -> 0.999999))
        .get()
        .satisfies(
            d -> assertThat(d).isBetween(Duration.ofMillis(119_999), Duration.ofSeconds(120)));
  }

  @Test
  void invalidSchedulesAreRejected() {
    assertThatThrownBy(() -> new RetrySchedule(List.of(), 0.1))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> new RetrySchedule(List.of(Duration.ZERO), 0.1))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> new RetrySchedule(List.of(Duration.ofSeconds(1)), 0.6))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> RetrySchedule.standard().next(0, () -> 0.5))
        .isInstanceOf(IllegalArgumentException.class);
  }
}
