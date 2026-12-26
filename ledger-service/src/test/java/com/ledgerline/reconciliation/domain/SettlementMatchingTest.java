package com.ledgerline.reconciliation.domain;

import static org.assertj.core.api.Assertions.assertThat;

import java.time.Instant;
import java.time.LocalDate;
import java.util.Optional;
import java.util.UUID;
import org.junit.jupiter.api.Test;

class SettlementMatchingTest {

  private static final LocalDate DAY = LocalDate.parse("2026-12-28");
  private static final ExpectedItem ITEM =
      new ExpectedItem(UUID.randomUUID(), UUID.randomUUID(), "USD", DAY, 10_000, 260, 9_740);

  private static ParsedFile.ReportLine line(String currency, LocalDate date, long gross, long fee) {
    return new ParsedFile.ReportLine(
        3,
        date,
        "B",
        "P",
        "pay_1_capture_1",
        "A",
        "CAPTURE",
        gross,
        fee,
        gross - fee,
        currency,
        Instant.parse("2026-12-25T10:00:00Z"));
  }

  private static ReportLineClass classify(ParsedFile.ReportLine line, boolean claimed) {
    return SettlementMatching.classify(line, Optional.of(ITEM), claimed);
  }

  @Test
  void classifiesEachDifferenceInAFixedOrder() {
    assertThat(classify(line("USD", DAY, 10_000, 260), false)).isEqualTo(ReportLineClass.MATCHED);
    assertThat(SettlementMatching.classify(line("USD", DAY, 10_000, 260), Optional.empty(), false))
        .isEqualTo(ReportLineClass.UNEXPECTED_IN_REPORT);
    assertThat(classify(line("EUR", DAY.plusDays(1), 1, 0), true))
        .isEqualTo(ReportLineClass.DUPLICATE_IN_REPORT);
    assertThat(classify(line("EUR", DAY.plusDays(1), 1, 0), false))
        .isEqualTo(ReportLineClass.CURRENCY_MISMATCH);
    assertThat(classify(line("USD", DAY.plusDays(1), 10_001, 0), false))
        .isEqualTo(ReportLineClass.AMOUNT_MISMATCH);
    assertThat(classify(line("USD", DAY.plusDays(1), 10_000, 261), false))
        .isEqualTo(ReportLineClass.FEE_MISMATCH);
    assertThat(classify(line("USD", DAY.plusDays(1), 10_000, 260), false))
        .isEqualTo(ReportLineClass.TIMING);
    assertThat(classify(line("USD", DAY.minusDays(1), 10_000, 260), false))
        .isEqualTo(ReportLineClass.TIMING);
  }
}
