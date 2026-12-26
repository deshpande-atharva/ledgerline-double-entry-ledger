package com.ledgerline.reconciliation.domain;

import static com.ledgerline.reconciliation.domain.ParserFixtures.CURRENCIES;
import static com.ledgerline.reconciliation.domain.ParserFixtures.bytes;
import static com.ledgerline.reconciliation.domain.ParserFixtures.status;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.junit.jupiter.api.Test;

class PayoutStatusParserTest {

  private static final UUID FILE = UUID.fromString("5b1f0a52-0d6c-4b8e-9d1e-0c9a7e6f5d4c");
  private static final UUID PAID = UUID.fromString("0b9f5f3e-7c1a-4c55-9e43-5a1c2b3d4e5f");
  private static final UUID RETURNED = UUID.fromString("1c2d3e4f-5a6b-4c7d-8e9f-0a1b2c3d4e5f");

  private static String valid() {
    return status(
        FILE.toString(),
        List.of(PAID + ",PAID,50.00,", RETURNED + ",RETURNED,12.34,ACCOUNT_CLOSED"),
        "50.00",
        "12.34");
  }

  private static void rejected(String content, RejectReason reason) {
    assertThatThrownBy(() -> PayoutStatusParser.parse(bytes(content), CURRENCIES))
        .isInstanceOfSatisfying(FileRejection.class, e -> assertThat(e.reason()).isEqualTo(reason));
  }

  @Test
  void parsesOutcomesInMinorUnitsOfTheFilesCurrency() {
    ParsedFile file = PayoutStatusParser.parse(bytes(valid()), CURRENCIES);

    assertThat(file.payoutFileId()).hasValue(FILE);
    assertThat(file.reference()).isEqualTo("BANK-1");
    assertThat(file.totalMinor()).isEqualTo(6_234);
    assertThat(List.<ParsedFile.Line>copyOf(file.lines()))
        .containsExactly(
            new ParsedFile.StatusLine(3, PAID, "PAID", 5_000, Optional.empty()),
            new ParsedFile.StatusLine(
                4, RETURNED, "RETURNED", 1_234, Optional.of("ACCOUNT_CLOSED")));
  }

  @Test
  void rejectsABodyThatDoesNotMatchItsChecksum() {
    rejected(valid().replace("ACCOUNT_CLOSED", "OTHER"), RejectReason.CHECKSUM_MISMATCH);
  }

  @Test
  void rejectsLinesWithInconsistentOutcomes() {
    rejected(
        status(FILE.toString(), List.of(PAID + ",PAID,50.00,OTHER"), "50.00", "0.00"),
        RejectReason.LINE_PARSE_ERROR);
    rejected(
        status(FILE.toString(), List.of(PAID + ",RETURNED,50.00,"), "0.00", "50.00"),
        RejectReason.LINE_PARSE_ERROR);
    rejected(
        status(FILE.toString(), List.of(PAID + ",RETURNED,50.00,LOST"), "0.00", "50.00"),
        RejectReason.LINE_PARSE_ERROR);
    rejected(
        status(FILE.toString(), List.of(PAID + ",PAID,50.0,"), "50.0", "0.00"),
        RejectReason.LINE_PARSE_ERROR);
    rejected(
        status(FILE.toString(), List.of(PAID + ",PENDING,50.00,"), "0.00", "0.00"),
        RejectReason.LINE_PARSE_ERROR);
    rejected(
        status(FILE.toString(), List.of("not-a-uuid,PAID,50.00,"), "50.00", "0.00"),
        RejectReason.LINE_PARSE_ERROR);
  }

  @Test
  void rejectsATrailerThatDisagreesWithTheLines() {
    rejected(
        status(FILE.toString(), List.of(PAID + ",PAID,50.00,"), "50.01", "0.00"),
        RejectReason.TRAILER_TOTAL_MISMATCH);
    String one = status(FILE.toString(), List.of(PAID + ",PAID,50.00,"), "50.00", "0.00");
    rejected(one.replace("\nT,1,", "\nT,2,"), RejectReason.TRAILER_COUNT_MISMATCH);
    rejected(status("not-a-uuid", List.of(), "0.00", "0.00"), RejectReason.MALFORMED_HEADER);
  }
}
