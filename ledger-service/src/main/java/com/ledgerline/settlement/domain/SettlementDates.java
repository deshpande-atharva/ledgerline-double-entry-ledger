package com.ledgerline.settlement.domain;

import java.time.Instant;
import java.time.LocalDate;
import java.time.ZonedDateTime;

/** Settlement dates of captured and refunded items. Pure functions. */
public final class SettlementDates {

  private SettlementDates() {}

  /**
   * The date an item recorded at {@code recordedAt} settles on. In the calendar's zone, an item
   * recorded on a business day before that day's cutoff trades that day; one recorded at or after
   * the cutoff, or on a weekend or holiday, trades on the next business day. The settlement date is
   * the trade day plus the lag in business days.
   *
   * <p>The cutoff of a day is the instant its local cutoff time denotes; a cutoff that falls in a
   * daylight-saving gap is moved forward by the gap, and in an overlap the earlier instant counts.
   */
  public static LocalDate settlementDate(
      Instant recordedAt, SettlementTerms terms, BusinessCalendar calendar) {
    return calendar.addBusinessDays(tradeDay(recordedAt, terms, calendar), terms.lagBusinessDays());
  }

  /** The business day an item recorded at {@code recordedAt} trades on (see above). */
  public static LocalDate tradeDay(
      Instant recordedAt, SettlementTerms terms, BusinessCalendar calendar) {
    LocalDate local = recordedAt.atZone(calendar.zone()).toLocalDate();
    if (calendar.isBusinessDay(local) && recordedAt.isBefore(cutoff(local, terms, calendar))) {
      return local;
    }
    return calendar.nextBusinessDay(local);
  }

  /** The instant of the cutoff on {@code date}. */
  public static Instant cutoff(LocalDate date, SettlementTerms terms, BusinessCalendar calendar) {
    return ZonedDateTime.of(date, terms.cutoffLocalTime(), calendar.zone()).toInstant();
  }

  /**
   * The exclusive upper bound of the instants whose items settle on or before {@code
   * settlementDate}: an item recorded at {@code t} has {@code settlementDate(t) <= settlementDate}
   * exactly when {@code t} is before the returned instant. It is the cutoff of the last trade day
   * whose settlement date is not after {@code settlementDate}.
   */
  public static Instant settledBefore(
      LocalDate settlementDate, SettlementTerms terms, BusinessCalendar calendar) {
    LocalDate lastSettling =
        calendar.isBusinessDay(settlementDate)
            ? settlementDate
            : calendar.previousBusinessDay(settlementDate);
    LocalDate lastTradeDay = calendar.subtractBusinessDays(lastSettling, terms.lagBusinessDays());
    return cutoff(lastTradeDay, terms, calendar);
  }
}
