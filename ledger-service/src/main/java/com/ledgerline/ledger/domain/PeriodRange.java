package com.ledgerline.ledger.domain;

import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.util.Objects;

/** Half-open period arithmetic. Periods are UTC; ledger reporting time zones are not modelled. */
public final class PeriodRange {

  private PeriodRange() {}

  public static void requireValid(Instant startsAt, Instant endsAt) {
    Objects.requireNonNull(startsAt, "startsAt");
    Objects.requireNonNull(endsAt, "endsAt");
    if (!startsAt.isBefore(endsAt)) {
      throw new LedgerException(
          LedgerErrorCode.INVALID_PERIOD,
          "a period must start before it ends: [" + startsAt + ", " + endsAt + ")");
    }
  }

  /** Whether {@code instant} lies in [startsAt, endsAt): the start is inside, the end is not. */
  public static boolean covers(Instant startsAt, Instant endsAt, Instant instant) {
    return !instant.isBefore(startsAt) && instant.isBefore(endsAt);
  }

  /** The UTC calendar month containing {@code instant}, as [first instant, first of next month). */
  public static Instant[] utcMonthOf(Instant instant) {
    LocalDate first = instant.atZone(ZoneOffset.UTC).toLocalDate().withDayOfMonth(1);
    return new Instant[] {
      first.atStartOfDay(ZoneOffset.UTC).toInstant(),
      first.plusMonths(1).atStartOfDay(ZoneOffset.UTC).toInstant()
    };
  }
}
