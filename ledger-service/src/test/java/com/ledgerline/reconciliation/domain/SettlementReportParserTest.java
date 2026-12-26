package com.ledgerline.reconciliation.domain;

import static com.ledgerline.reconciliation.domain.ParserFixtures.CURRENCIES;
import static com.ledgerline.reconciliation.domain.ParserFixtures.bytes;
import static com.ledgerline.reconciliation.domain.ParserFixtures.report;
import static com.ledgerline.reconciliation.domain.ParserFixtures.reportRow;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.time.Instant;
import java.time.LocalDate;
import java.util.List;
import org.junit.jupiter.api.Test;

class SettlementReportParserTest {

  private static final String CAPTURE = reportRow("pay_1_capture_1", "CAPTURE", 10_000, 260);
  private static final String REFUND = reportRow("pay_1_refund_2_1", "REFUND", -2_000, 0);

  private static void rejected(String content, RejectReason reason) {
    assertThatThrownBy(() -> SettlementReportParser.parse(bytes(content), CURRENCIES))
        .isInstanceOfSatisfying(FileRejection.class, e -> assertThat(e.reason()).isEqualTo(reason));
  }

  @Test
  void parsesCapturesAndRefundsWithTheirNets() {
    ParsedFile file =
        SettlementReportParser.parse(bytes(report(List.of(CAPTURE, REFUND))), CURRENCIES);

    assertThat(file.currency()).isEqualTo("USD");
    assertThat(file.businessDate()).isEqualTo(LocalDate.parse("2026-12-28"));
    assertThat(file.reference()).isEqualTo("SIM-A-20261228");
    assertThat(file.totalMinor()).isEqualTo(7_740);
    assertThat(file.lines())
        .first()
        .isEqualTo(
            new ParsedFile.ReportLine(
                3,
                LocalDate.parse("2026-12-28"),
                "SIM-A-20261228",
                "ref-pay_1_capture_1",
                "pay_1_capture_1",
                "auth-1",
                "CAPTURE",
                10_000,
                260,
                9_740,
                "USD",
                Instant.parse("2026-12-25T10:00:00Z")));
  }

  @Test
  void rejectsRowsWhoseAmountsAreInconsistent() {
    rejected(
        report(List.of(CAPTURE.replace(",9740,", ",9741,"))).replace(",9740\n", ",9741\n"),
        RejectReason.LINE_PARSE_ERROR);
    rejected(
        report(List.of(reportRow("pay_2_capture_1", "CAPTURE", -100, 0))),
        RejectReason.LINE_PARSE_ERROR);
    rejected(
        report(List.of(reportRow("pay_2_refund_1_1", "REFUND", 100, 0))),
        RejectReason.LINE_PARSE_ERROR);
    rejected(
        report(List.of(reportRow("pay_2_capture_1", "CAPTURE", 100, -1))),
        RejectReason.LINE_PARSE_ERROR);
    rejected(
        report(List.of(reportRow("pay_2_capture_1", "SALE", 100, 0))),
        RejectReason.LINE_PARSE_ERROR);
    rejected(
        report(List.of(CAPTURE.replace("2026-12-25T10:00:00Z", "yesterday"))),
        RejectReason.LINE_PARSE_ERROR);
  }

  @Test
  void rejectsATrailerThatDisagreesWithTheRows() {
    String valid = report(List.of(CAPTURE, REFUND));
    rejected(valid.replace("T,2,", "T,1,"), RejectReason.TRAILER_COUNT_MISMATCH);
    rejected(
        valid.replace("T,2,8000,260,7740", "T,2,8000,261,7739"),
        RejectReason.TRAILER_TOTAL_MISMATCH);
    rejected(valid.replace("T,2,8000,260,7740", "T,2,8000,260"), RejectReason.MALFORMED_TRAILER);
  }

  @Test
  void rejectsAMalformedHeader() {
    String valid = report(List.of(CAPTURE));
    rejected(valid.replace("H,1,", "H,2,"), RejectReason.UNSUPPORTED_FORMAT_VERSION);
    rejected(valid.replace(",USD,SIM", ",usd,SIM"), RejectReason.UNKNOWN_CURRENCY);
    rejected(valid.replace(",SIM-A-20261228\n", ",SIM A\n"), RejectReason.MALFORMED_HEADER);
  }
}
