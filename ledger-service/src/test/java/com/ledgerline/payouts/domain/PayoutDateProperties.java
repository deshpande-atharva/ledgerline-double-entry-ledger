package com.ledgerline.payouts.domain;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.settlement.domain.BusinessCalendar;
import java.time.DayOfWeek;
import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneId;
import java.util.List;
import java.util.Set;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;

/**
 * Compares the payout calendar rules with a naive reference that walks the calendar one day at a
 * time: a WEEKLY payout date is the first business day on or after some occurrence of the weekly
 * day, a wallet movement is payable after its hold counted in business days from the first business
 * day on or after its local effective day, and arrival is the payout date plus the lag in business
 * days.
 */
class PayoutDateProperties {

  private static final List<ZoneId> ZONES =
      List.of(ZoneId.of("UTC"), ZoneId.of("America/New_York"), ZoneId.of("Asia/Kolkata"));
  private static final LocalDate FIRST_DAY = LocalDate.of(2026, 9, 1);
  private static final int SPAN_DAYS = 200;

  record Case(
      BusinessCalendar calendar,
      PayoutSchedule schedule,
      DayOfWeek weeklyDay,
      LocalDate date,
      Instant effectiveAt,
      int days) {}

  @Property(tries = 2000)
  void payoutDatesEqualTheNaiveReference(@ForAll("cases") Case c) {
    assertThat(PayoutDates.isPayoutDate(c.schedule(), c.weeklyDay(), c.calendar(), c.date()))
        .isEqualTo(referenceIsPayoutDate(c.schedule(), c.weeklyDay(), c.calendar(), c.date()));
  }

  @Property(tries = 1000)
  void theNextPayoutDateIsTheFirstPayoutDateOnOrAfterTheDay(@ForAll("cases") Case c) {
    LocalDate next =
        PayoutDates.nextPayoutDate(c.schedule(), c.weeklyDay(), c.calendar(), c.date());
    assertThat(referenceIsPayoutDate(c.schedule(), c.weeklyDay(), c.calendar(), next)).isTrue();
    for (LocalDate d = c.date(); d.isBefore(next); d = d.plusDays(1)) {
      assertThat(referenceIsPayoutDate(c.schedule(), c.weeklyDay(), c.calendar(), d))
          .as("%s precedes %s", d, next)
          .isFalse();
    }
  }

  @Property(tries = 2000)
  void walletItemsArePayableAfterTheirHoldInBusinessDays(@ForAll("cases") Case c) {
    LocalDate day = c.effectiveAt().atZone(c.calendar().zone()).toLocalDate();
    while (!referenceBusinessDay(c.calendar(), day)) {
      day = day.plusDays(1);
    }
    LocalDate expected = referenceAddBusinessDays(c.calendar(), day, c.days());
    assertThat(PayoutDates.walletPayableOn(c.effectiveAt(), c.days(), c.calendar()))
        .isEqualTo(expected);
  }

  @Property(tries = 2000)
  void arrivalIsThePayoutDatePlusTheLagInBusinessDays(@ForAll("cases") Case c) {
    assertThat(PayoutDates.expectedArrival(c.date(), c.days(), c.calendar()))
        .isEqualTo(referenceAddBusinessDays(c.calendar(), c.date(), c.days()));
  }

  @Provide
  Arbitrary<Case> cases() {
    Arbitrary<Set<LocalDate>> holidays =
        Arbitraries.integers()
            .between(0, SPAN_DAYS + 60)
            .map(FIRST_DAY::plusDays)
            .set()
            .ofMaxSize(60);
    Arbitrary<BusinessCalendar> calendars =
        Combinators.combine(Arbitraries.of(ZONES), holidays)
            .as((zone, h) -> new BusinessCalendar("PROP", zone, h));
    Arbitrary<LocalDate> dates =
        Arbitraries.integers().between(0, SPAN_DAYS).map(FIRST_DAY::plusDays);
    Arbitrary<Instant> instants =
        Arbitraries.longs()
            .between(0, SPAN_DAYS * 86_400L)
            .map(s -> FIRST_DAY.atStartOfDay(ZoneId.of("UTC")).toInstant().plusSeconds(s));
    return Combinators.combine(
            calendars,
            Arbitraries.of(PayoutSchedule.class),
            Arbitraries.of(DayOfWeek.class),
            dates,
            instants,
            Arbitraries.integers().between(0, 10))
        .as(Case::new);
  }

  private static boolean referenceBusinessDay(BusinessCalendar calendar, LocalDate day) {
    return day.getDayOfWeek() != DayOfWeek.SATURDAY
        && day.getDayOfWeek() != DayOfWeek.SUNDAY
        && !calendar.holidays().contains(day);
  }

  private static LocalDate referenceOnOrAfter(BusinessCalendar calendar, LocalDate day) {
    LocalDate d = day;
    while (!referenceBusinessDay(calendar, d)) {
      d = d.plusDays(1);
    }
    return d;
  }

  private static LocalDate referenceAddBusinessDays(
      BusinessCalendar calendar, LocalDate day, int n) {
    LocalDate d = day;
    for (int added = 0; added < n; ) {
      d = d.plusDays(1);
      if (referenceBusinessDay(calendar, d)) {
        added++;
      }
    }
    return d;
  }

  private static boolean referenceIsPayoutDate(
      PayoutSchedule schedule, DayOfWeek weeklyDay, BusinessCalendar calendar, LocalDate date) {
    if (!referenceBusinessDay(calendar, date)) {
      return false;
    }
    if (schedule == PayoutSchedule.DAILY) {
      return true;
    }
    for (LocalDate d = date.minusDays(400); !d.isAfter(date); d = d.plusDays(1)) {
      if (d.getDayOfWeek() == weeklyDay && referenceOnOrAfter(calendar, d).equals(date)) {
        return true;
      }
    }
    return false;
  }
}
