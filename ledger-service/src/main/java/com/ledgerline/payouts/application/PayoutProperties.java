package com.ledgerline.payouts.application;

import java.nio.file.Path;
import java.time.Duration;
import java.time.LocalTime;
import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.boot.context.properties.bind.DefaultValue;

/**
 * Payout processing.
 *
 * @param fileDirectory where payout instruction files are written
 * @param submittedOverdueThreshold how long a payout may stay SUBMITTED without an outcome before
 *     it becomes a HIGH review item
 * @param eligibleOverdueThreshold how long an enabled merchant's payable items may wait past the
 *     payout date that should have paid them before they become a HIGH review item
 * @param scheduler when payout jobs launch on their own
 */
@ConfigurationProperties("ledgerline.payouts")
public record PayoutProperties(
    @DefaultValue("payout-files") Path fileDirectory,
    @DefaultValue("3d") Duration submittedOverdueThreshold,
    @DefaultValue("2d") Duration eligibleOverdueThreshold,
    @DefaultValue Scheduler scheduler) {

  public PayoutProperties {
    if (submittedOverdueThreshold.isNegative() || eligibleOverdueThreshold.isNegative()) {
      throw new IllegalArgumentException("overdue thresholds must not be negative");
    }
  }

  /**
   * @param enabled whether payout jobs launch on their own
   * @param catchUpDays payout dates before today that are launched again; completed dates are
   *     no-ops
   * @param assembleAfter the UTC time of day from which today's payouts are assembled; an assembly
   *     runs once per date, so items that become payable later in the day wait for the next payout
   *     date
   */
  public record Scheduler(
      @DefaultValue("false") boolean enabled,
      @DefaultValue("3") int catchUpDays,
      @DefaultValue("18:00") LocalTime assembleAfter) {

    public Scheduler {
      if (catchUpDays < 0 || catchUpDays > 30) {
        throw new IllegalArgumentException("catch-up-days must be between 0 and 30");
      }
    }
  }
}
