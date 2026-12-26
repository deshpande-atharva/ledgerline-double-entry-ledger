package com.ledgerline.payouts.domain;

import com.ledgerline.settlement.domain.BusinessCalendar;
import java.time.DayOfWeek;
import java.time.Instant;
import java.time.LocalDate;
import java.time.temporal.TemporalAdjusters;

/** The calendar rules of payouts, on the merchant's business calendar. */
public final class PayoutDates {

  private static final int MAX_WEEKS_BACK = 530;

  private PayoutDates() {}

  /**
   * Whether {@code date} is a payout date: for DAILY, any business day; for WEEKLY, the first
   * business day on or after a {@code weeklyDay}, so a holiday on the weekly day moves that week's
   * payout to the next business day.
   */
  public static boolean isPayoutDate(
      PayoutSchedule schedule, DayOfWeek weeklyDay, BusinessCalendar calendar, LocalDate date) {
    if (!calendar.isBusinessDay(date)) {
      return false;
    }
    if (schedule == PayoutSchedule.DAILY) {
      return true;
    }
    LocalDate nominal = date.with(TemporalAdjusters.previousOrSame(weeklyDay));
    for (int week = 0; week < MAX_WEEKS_BACK; week++) {
      LocalDate paid = onOrAfter(calendar, nominal);
      if (paid.equals(date)) {
        return true;
      }
      if (paid.isBefore(date)) {
        return false;
      }
      nominal = nominal.minusWeeks(1);
    }
    return false;
  }

  /** The first payout date on or after {@code date}. */
  public static LocalDate nextPayoutDate(
      PayoutSchedule schedule, DayOfWeek weeklyDay, BusinessCalendar calendar, LocalDate date) {
    LocalDate candidate = date;
    for (int day = 0; day < 7 * MAX_WEEKS_BACK; day++) {
      if (isPayoutDate(schedule, weeklyDay, calendar, candidate)) {
        return candidate;
      }
      candidate = candidate.plusDays(1);
    }
    throw new IllegalStateException("no payout date within ten years of " + date);
  }

  /** {@code date} if it is a business day, otherwise the next business day. */
  public static LocalDate onOrAfter(BusinessCalendar calendar, LocalDate date) {
    return calendar.isBusinessDay(date) ? date : calendar.nextBusinessDay(date);
  }

  /**
   * The first payout date on which a wallet movement effective at {@code effectiveAt} is payable:
   * its effective day in the calendar's zone, moved to a business day, plus the hold in business
   * days.
   */
  public static LocalDate walletPayableOn(
      Instant effectiveAt, int holdBusinessDays, BusinessCalendar calendar) {
    LocalDate day = effectiveAt.atZone(calendar.zone()).toLocalDate();
    return calendar.addBusinessDays(onOrAfter(calendar, day), holdBusinessDays);
  }

  /** The date a payout made on {@code payoutDate} is expected at its destination. */
  public static LocalDate expectedArrival(
      LocalDate payoutDate, int lagBusinessDays, BusinessCalendar calendar) {
    return calendar.addBusinessDays(payoutDate, lagBusinessDays);
  }

  /** The default minimum payout: one major unit of a currency with {@code exponent} decimals. */
  public static long defaultMinimumMinor(int exponent) {
    long minimum = 1;
    for (int i = 0; i < exponent; i++) {
      minimum = Math.multiplyExact(minimum, 10L);
    }
    return minimum;
  }
}
