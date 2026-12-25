package com.ledgerline.settlement.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneId;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.Test;

class SettlementDatesTest {

  private static final ZoneId NEW_YORK = ZoneId.of("America/New_York");
  private static final BusinessCalendar US =
      new BusinessCalendar(
          "US",
          NEW_YORK,
          Set.of(LocalDate.of(2026, 12, 25), LocalDate.of(2027, 1, 1), LocalDate.of(2027, 1, 18)));

  private static SettlementTerms terms(String cutoff, int lag) {
    return new SettlementTerms(
        UUID.randomUUID(), CurrencyCode.of("USD"), "US", LocalTime.parse(cutoff), lag);
  }

  private static LocalDate settle(String instant, SettlementTerms terms) {
    return SettlementDates.settlementDate(Instant.parse(instant), terms, US);
  }

  @Test
  void beforeTheCutoffOnABusinessDayTradesThatDay() {
    assertThat(settle("2026-12-16T21:59:59.999999Z", terms("17:00", 1)))
        .isEqualTo(LocalDate.of(2026, 12, 17));
  }

  @Test
  void exactlyAtTheCutoffTradesTheNextBusinessDay() {
    assertThat(settle("2026-12-16T22:00:00Z", terms("17:00", 1)))
        .isEqualTo(LocalDate.of(2026, 12, 18));
  }

  @Test
  void fridayAfterTheCutoffTradesMondayAndSettlesTuesday() {
    assertThat(settle("2026-12-18T23:00:00Z", terms("17:00", 1)))
        .isEqualTo(LocalDate.of(2026, 12, 22));
  }

  @Test
  void weekendCapturesTradeOnMonday() {
    assertThat(settle("2026-12-19T15:00:00Z", terms("17:00", 0)))
        .isEqualTo(LocalDate.of(2026, 12, 21));
  }

  @Test
  void aHolidayMondayPushesTheTradeDayToTuesday() {
    assertThat(settle("2027-01-15T23:30:00Z", terms("17:00", 1)))
        .isEqualTo(LocalDate.of(2027, 1, 20));
  }

  @Test
  void theLastBusinessDayOfTheYearSettlesAfterTheNewYearHoliday() {
    assertThat(settle("2026-12-31T20:00:00Z", terms("17:00", 1)))
        .isEqualTo(LocalDate.of(2027, 1, 4));
    assertThat(settle("2026-12-31T22:30:00Z", terms("17:00", 1)))
        .isEqualTo(LocalDate.of(2027, 1, 5));
  }

  @Test
  void theLocalDateIsTakenInTheCalendarZoneNotUtc() {
    assertThat(settle("2026-12-22T03:00:00Z", terms("23:00", 0)))
        .isEqualTo(LocalDate.of(2026, 12, 21));
  }

  @Test
  void aCutoffInsideTheSpringForwardGapMovesForwardByTheGap() {
    assertThat(SettlementDates.cutoff(LocalDate.of(2027, 3, 14), terms("02:30", 0), US))
        .isEqualTo(Instant.parse("2027-03-14T07:30:00Z"));
  }

  @Test
  void aCutoffInsideTheFallBackOverlapIsItsEarlierInstant() {
    assertThat(SettlementDates.cutoff(LocalDate.of(2026, 11, 1), terms("01:30", 0), US))
        .isEqualTo(Instant.parse("2026-11-01T05:30:00Z"));
  }

  @Test
  void settledBeforeIsTheCutoffOfTheLastTradeDaySettlingByTheDate() {
    SettlementTerms terms = terms("17:00", 1);
    assertThat(SettlementDates.settledBefore(LocalDate.of(2026, 12, 22), terms, US))
        .isEqualTo(Instant.parse("2026-12-21T22:00:00Z"));
    assertThat(SettlementDates.settledBefore(LocalDate.of(2027, 1, 3), terms, US))
        .isEqualTo(Instant.parse("2026-12-30T22:00:00Z"));
    assertThat(SettlementDates.settledBefore(LocalDate.of(2027, 1, 4), terms, US))
        .isEqualTo(Instant.parse("2026-12-31T22:00:00Z"));
  }

  @Test
  void termsRejectAFractionalCutoffAndALagOutOfRange() {
    assertThatThrownBy(() -> terms("17:00:30", 1))
        .isInstanceOfSatisfying(
            SettlementException.class,
            e -> assertThat(e.code()).isEqualTo(SettlementErrorCode.INVALID_SETTLEMENT_TERMS));
    assertThatThrownBy(() -> terms("17:00", -1)).isInstanceOf(SettlementException.class);
    assertThatThrownBy(() -> terms("17:00", SettlementTerms.MAX_LAG + 1))
        .isInstanceOf(SettlementException.class);
    assertThat(terms("17:00", SettlementTerms.MAX_LAG).lagBusinessDays())
        .isEqualTo(SettlementTerms.MAX_LAG);
  }

  @Test
  void aCalendarWithoutBusinessDaysFailsInsteadOfLooping() {
    java.util.Set<LocalDate> every = new java.util.HashSet<>();
    for (LocalDate d = LocalDate.of(2026, 1, 1);
        d.isBefore(LocalDate.of(2037, 1, 1));
        d = d.plusDays(1)) {
      every.add(d);
    }
    BusinessCalendar closed = new BusinessCalendar("CLOSED", NEW_YORK, every);
    assertThatThrownBy(() -> closed.nextBusinessDay(LocalDate.of(2026, 6, 1)))
        .isInstanceOfSatisfying(
            SettlementException.class,
            e -> assertThat(e.code()).isEqualTo(SettlementErrorCode.INVALID_CALENDAR));
  }
}
