package com.ledgerline.settlement.domain;

import java.time.DayOfWeek;
import java.time.LocalDate;
import java.time.ZoneId;
import java.util.Objects;
import java.util.Set;

/**
 * A business-day calendar: a time zone and a set of holidays. Saturdays, Sundays and holidays are
 * not business days.
 */
public record BusinessCalendar(String code, ZoneId zone, Set<LocalDate> holidays) {

  /** Business days are searched at most this far, so a calendar of only holidays cannot loop. */
  private static final int MAX_SEARCH_DAYS = 3660;

  public BusinessCalendar {
    Objects.requireNonNull(code, "code");
    Objects.requireNonNull(zone, "zone");
    holidays = Set.copyOf(holidays);
  }

  public boolean isBusinessDay(LocalDate date) {
    DayOfWeek day = date.getDayOfWeek();
    return day != DayOfWeek.SATURDAY && day != DayOfWeek.SUNDAY && !holidays.contains(date);
  }

  /** The first business day strictly after {@code date}. */
  public LocalDate nextBusinessDay(LocalDate date) {
    return step(date, 1);
  }

  /** The last business day strictly before {@code date}. */
  public LocalDate previousBusinessDay(LocalDate date) {
    return step(date, -1);
  }

  /** {@code date} moved forward by {@code days} business days; {@code date} itself if zero. */
  public LocalDate addBusinessDays(LocalDate date, int days) {
    if (days < 0) {
      throw new IllegalArgumentException("days must not be negative");
    }
    LocalDate result = date;
    for (int i = 0; i < days; i++) {
      result = nextBusinessDay(result);
    }
    return result;
  }

  /** {@code date} moved back by {@code days} business days; {@code date} itself if zero. */
  public LocalDate subtractBusinessDays(LocalDate date, int days) {
    if (days < 0) {
      throw new IllegalArgumentException("days must not be negative");
    }
    LocalDate result = date;
    for (int i = 0; i < days; i++) {
      result = previousBusinessDay(result);
    }
    return result;
  }

  private LocalDate step(LocalDate date, int direction) {
    LocalDate candidate = date;
    for (int i = 0; i < MAX_SEARCH_DAYS; i++) {
      candidate = candidate.plusDays(direction);
      if (isBusinessDay(candidate)) {
        return candidate;
      }
    }
    throw new SettlementException(
        SettlementErrorCode.INVALID_CALENDAR,
        "calendar " + code + " has no business day within " + MAX_SEARCH_DAYS + " days of " + date);
  }
}
