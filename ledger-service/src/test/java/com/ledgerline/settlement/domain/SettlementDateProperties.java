package com.ledgerline.settlement.domain;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.shared.money.CurrencyCode;
import java.time.DayOfWeek;
import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalDateTime;
import java.time.LocalTime;
import java.time.ZoneId;
import java.time.ZoneOffset;
import java.time.zone.ZoneOffsetTransition;
import java.time.zone.ZoneRules;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;

/**
 * Compares settlement dates with a naive reference that walks the calendar one day at a time and
 * resolves local cutoffs from the zone's offsets directly. Africa/Cairo changes its clocks around
 * midnight on a Thursday and a Friday, so gaps and overlaps fall on business days there.
 */
class SettlementDateProperties {

  private static final List<ZoneId> ZONES =
      List.of(
          ZoneId.of("America/New_York"),
          ZoneId.of("Africa/Cairo"),
          ZoneId.of("Australia/Lord_Howe"),
          ZoneId.of("Asia/Kolkata"),
          ZoneId.of("Pacific/Auckland"),
          ZoneId.of("UTC"));

  private static final LocalDate FIRST_DAY = LocalDate.of(2026, 9, 1);
  private static final int SPAN_DAYS = 300;

  record Case(BusinessCalendar calendar, SettlementTerms terms, Instant recordedAt, LocalDate on) {}

  @Property(tries = 2000)
  void settlementDateEqualsTheNaiveReference(@ForAll("cases") Case c) {
    assertThat(SettlementDates.settlementDate(c.recordedAt(), c.terms(), c.calendar()))
        .isEqualTo(referenceSettlementDate(c.recordedAt(), c.terms(), c.calendar()));
  }

  @Property(tries = 2000)
  void settledBeforeBoundsExactlyTheItemsSettlingByTheDate(@ForAll("cases") Case c) {
    LocalDate settles = referenceSettlementDate(c.recordedAt(), c.terms(), c.calendar());
    Instant bound = SettlementDates.settledBefore(c.on(), c.terms(), c.calendar());
    assertThat(c.recordedAt().isBefore(bound)).isEqualTo(!settles.isAfter(c.on()));
  }

  @Provide
  Arbitrary<Case> cases() {
    Arbitrary<ZoneId> zones = Arbitraries.of(ZONES);
    Arbitrary<Set<LocalDate>> holidays =
        Arbitraries.integers()
            .between(0, SPAN_DAYS + 60)
            .map(FIRST_DAY::plusDays)
            .set()
            .ofMaxSize(40);
    Arbitrary<LocalTime> cutoffs =
        Arbitraries.oneOf(
            Arbitraries.integers().between(0, 24 * 60 - 1).map(m -> LocalTime.of(m / 60, m % 60)),
            Arbitraries.of(
                LocalTime.of(0, 0),
                LocalTime.of(0, 30),
                LocalTime.of(1, 30),
                LocalTime.of(2, 30),
                LocalTime.of(23, 30)));
    Arbitrary<Integer> lags = Arbitraries.integers().between(0, 5);
    Arbitrary<Instant> instants =
        Arbitraries.longs()
            .between(0, SPAN_DAYS * 86_400L * 1_000_000L)
            .map(micros ->
                FIRST_DAY.atStartOfDay(ZoneOffset.UTC).toInstant().plusNanos(micros * 1_000L));
    Arbitrary<LocalDate> dates =
        Arbitraries.integers().between(0, SPAN_DAYS + 30).map(FIRST_DAY::plusDays);
    return Combinators.combine(zones, holidays, cutoffs, lags, instants, dates)
        .as((zone, days, cutoff, lag, at, on) -> {
          BusinessCalendar calendar = new BusinessCalendar("P", zone, days);
          SettlementTerms terms =
              new SettlementTerms(UUID.randomUUID(), CurrencyCode.of("USD"), "P", cutoff, lag);
          return new Case(calendar, terms, at, on);
        });
  }

  private static LocalDate referenceSettlementDate(
      Instant at, SettlementTerms terms, BusinessCalendar calendar) {
    ZoneId zone = calendar.zone();
    LocalDate day = LocalDateTime.ofInstant(at, zone).toLocalDate();
    if (!(isBusinessDay(day, calendar)
        && at.isBefore(referenceCutoff(day, terms.cutoffLocalTime(), zone)))) {
      day = day.plusDays(1);
      while (!isBusinessDay(day, calendar)) {
        day = day.plusDays(1);
      }
    }
    int remaining = terms.lagBusinessDays();
    while (remaining > 0) {
      day = day.plusDays(1);
      if (isBusinessDay(day, calendar)) {
        remaining--;
      }
    }
    return day;
  }

  private static Instant referenceCutoff(LocalDate day, LocalTime time, ZoneId zone) {
    LocalDateTime local = day.atTime(time);
    ZoneRules rules = zone.getRules();
    List<ZoneOffset> offsets = rules.getValidOffsets(local);
    if (offsets.isEmpty()) {
      ZoneOffsetTransition gap = rules.getTransition(local);
      return local.plus(gap.getDuration()).toInstant(gap.getOffsetAfter());
    }
    return offsets.stream().map(local::toInstant).min(Instant::compareTo).orElseThrow();
  }

  private static boolean isBusinessDay(LocalDate day, BusinessCalendar calendar) {
    return day.getDayOfWeek() != DayOfWeek.SATURDAY
        && day.getDayOfWeek() != DayOfWeek.SUNDAY
        && !calendar.holidays().contains(day);
  }
}
