package com.ledgerline.payouts.domain;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.settlement.domain.BusinessCalendar;
import java.time.Instant;
import java.time.LocalDate;
import java.time.ZoneId;
import java.util.Optional;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.Test;

class PayoutEligibilityTest {

  private static final BusinessCalendar NEW_YORK =
      new BusinessCalendar("NY", ZoneId.of("America/New_York"), Set.of(LocalDate.of(2026, 12, 28)));

  private static PayableItem card(long amount) {
    return new PayableItem(
        UUID.randomUUID(), Movement.CAPTURE, true, amount, Instant.parse("2026-12-21T15:00:00Z"));
  }

  private static PayableItem wallet(Movement movement, long amount, String effectiveAt) {
    return new PayableItem(UUID.randomUUID(), movement, false, amount, Instant.parse(effectiveAt));
  }

  @Test
  void aCardItemIsPayableOnlyOnceItsBatchHasClosed() {
    PayableItem item = card(1000);
    LocalDate any = LocalDate.of(2026, 12, 1);
    assertThat(PayoutEligibility.payableOn(item, Optional.empty(), 2, NEW_YORK)).isEmpty();
    assertThat(PayoutEligibility.eligible(item, Optional.empty(), 2, NEW_YORK, any)).isFalse();
    Instant closed = Instant.parse("2026-12-23T03:00:00Z");
    assertThat(PayoutEligibility.payableOn(item, Optional.of(closed), 2, NEW_YORK))
        .contains(LocalDate.of(2026, 12, 22));
    assertThat(PayoutEligibility.eligible(item, Optional.of(closed), 2, NEW_YORK, any)).isTrue();
  }

  @Test
  void aWalletItemWaitsItsHoldInBusinessDaysOfTheMerchantsCalendar() {
    PayableItem friday = wallet(Movement.CAPTURE, 500, "2026-12-26T02:00:00Z");
    assertThat(PayoutEligibility.payableOn(friday, Optional.empty(), 2, NEW_YORK))
        .contains(LocalDate.of(2026, 12, 30));
    assertThat(
            PayoutEligibility.eligible(
                friday, Optional.empty(), 2, NEW_YORK, LocalDate.of(2026, 12, 29)))
        .isFalse();
    assertThat(
            PayoutEligibility.eligible(
                friday, Optional.empty(), 2, NEW_YORK, LocalDate.of(2026, 12, 30)))
        .isTrue();
  }

  @Test
  void aWalletItemOnAWeekendStartsItsHoldOnTheNextBusinessDay() {
    PayableItem saturday = wallet(Movement.REFUND, -200, "2026-12-26T18:00:00Z");
    assertThat(PayoutEligibility.payableOn(saturday, Optional.empty(), 0, NEW_YORK))
        .contains(LocalDate.of(2026, 12, 29));
    assertThat(PayoutEligibility.payableOn(saturday, Optional.empty(), 1, NEW_YORK))
        .contains(LocalDate.of(2026, 12, 30));
  }
}
