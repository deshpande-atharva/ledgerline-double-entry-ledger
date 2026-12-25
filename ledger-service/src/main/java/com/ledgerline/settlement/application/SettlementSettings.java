package com.ledgerline.settlement.application;

import java.time.Duration;
import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.boot.context.properties.bind.DefaultValue;

/**
 * Settlement processing.
 *
 * @param chunkSize items assigned per database transaction of the assignment step
 * @param overdueThreshold how long a captured or refunded item may stay unassigned past its
 *     settlement date before it becomes a HIGH review item
 * @param scheduler when settlement jobs launch on their own
 */
@ConfigurationProperties("ledgerline.settlement")
public record SettlementSettings(
    @DefaultValue("200") int chunkSize,
    @DefaultValue("2d") Duration overdueThreshold,
    @DefaultValue Scheduler scheduler) {

  public SettlementSettings {
    if (chunkSize < 1 || chunkSize > 10_000) {
      throw new IllegalArgumentException("chunk-size must be between 1 and 10000");
    }
    if (overdueThreshold.isNegative()) {
      throw new IllegalArgumentException("overdue-threshold must not be negative");
    }
  }

  /**
   * @param enabled whether jobs launch on their own
   * @param grace wait after a cutoff before the batch of that trade day is assembled, so captures
   *     recorded just before the cutoff have committed
   * @param catchUpDays settlement dates before the latest due one that are launched again; dates
   *     already completed are no-ops
   */
  public record Scheduler(
      @DefaultValue("false") boolean enabled,
      @DefaultValue("10m") Duration grace,
      @DefaultValue("7") int catchUpDays) {

    public Scheduler {
      if (grace.isNegative() || catchUpDays < 0 || catchUpDays > 60) {
        throw new IllegalArgumentException(
            "grace must not be negative and catch-up-days must be between 0 and 60");
      }
    }
  }
}
