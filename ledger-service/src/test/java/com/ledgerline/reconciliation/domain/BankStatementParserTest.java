package com.ledgerline.reconciliation.domain;

import static com.ledgerline.reconciliation.domain.ParserFixtures.CURRENCIES;
import static com.ledgerline.reconciliation.domain.ParserFixtures.bytes;
import static com.ledgerline.reconciliation.domain.ParserFixtures.statement;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.time.LocalDate;
import java.util.List;
import org.junit.jupiter.api.Test;

class BankStatementParserTest {

  private static final String DEPOSIT =
      "2026-12-28,BANK-1,SETTLEMENT SIM-A,9750,STL:SIM-A:20261228";
  private static final String PAYOUT =
      "2026-12-28,BANK-2,PAYOUT,-5000,PAYOUT:0b9f5f3e-7c1a-4c55-9e43-5a1c2b3d4e5f";
  private static final String FEE = "2026-12-28,BANK-3,SERVICE FEE,-25,FEE";

  private static void rejected(String content, RejectReason reason) {
    assertThatThrownBy(() -> BankStatementParser.parse(bytes(content), CURRENCIES))
        .isInstanceOfSatisfying(FileRejection.class, e -> assertThat(e.reason()).isEqualTo(reason));
  }

  @Test
  void parsesAStatementWhoseLinesCarryTheOpeningToTheClosingBalance() {
    ParsedFile file =
        BankStatementParser.parse(
            bytes(statement(100_000, List.of(DEPOSIT, PAYOUT, FEE))), CURRENCIES);

    assertThat(file.formatVersion()).isEqualTo("LLBANKSTMT-1");
    assertThat(file.currency()).isEqualTo("USD");
    assertThat(file.businessDate()).isEqualTo(LocalDate.parse("2026-12-28"));
    assertThat(file.reference()).isEqualTo("ACC-1");
    assertThat(file.totalMinor()).isEqualTo(4_725);
    assertThat(file.openingBalanceMinor()).hasValue(100_000);
    assertThat(file.closingBalanceMinor()).hasValue(104_725);
    assertThat(List.<ParsedFile.Line>copyOf(file.lines()))
        .containsExactly(
            new ParsedFile.StatementLine(
                3,
                LocalDate.parse("2026-12-28"),
                "BANK-1",
                "SETTLEMENT SIM-A",
                9_750,
                "STL:SIM-A:20261228"),
            new ParsedFile.StatementLine(
                4,
                LocalDate.parse("2026-12-28"),
                "BANK-2",
                "PAYOUT",
                -5_000,
                "PAYOUT:0b9f5f3e-7c1a-4c55-9e43-5a1c2b3d4e5f"),
            new ParsedFile.StatementLine(
                5, LocalDate.parse("2026-12-28"), "BANK-3", "SERVICE FEE", -25, "FEE"));
  }

  @Test
  void parsesAnEmptyStatement() {
    ParsedFile file = BankStatementParser.parse(bytes(statement(7, List.of())), CURRENCIES);
    assertThat(file.lines()).isEmpty();
    assertThat(file.closingBalanceMinor()).hasValue(7);
  }

  @Test
  void rejectsATrailerThatDisagreesWithTheLines() {
    String valid = statement(100_000, List.of(DEPOSIT, FEE));
    rejected(valid.replace("T,2,", "T,3,"), RejectReason.TRAILER_COUNT_MISMATCH);
    rejected(valid.replace("T,2,9750,25,", "T,2,9751,25,"), RejectReason.TRAILER_TOTAL_MISMATCH);
    rejected(valid.replace(",109725\n", ",109726\n"), RejectReason.STATEMENT_UNBALANCED);
    rejected(valid.replace("T,2,9750,25,109725", "T,2,9750,25"), RejectReason.MALFORMED_TRAILER);
    rejected(
        valid.replace("T,2,9750,25,109725", "T,2,9750,25,1e5"), RejectReason.MALFORMED_TRAILER);
    rejected(valid.substring(0, valid.indexOf("T,")), RejectReason.MALFORMED_TRAILER);
  }

  @Test
  void rejectsAMalformedHeaderOrColumnLine() {
    String valid = statement(0, List.of(DEPOSIT));
    rejected(
        valid.replace("LLBANKSTMT-1", "LLBANKSTMT-2"), RejectReason.UNSUPPORTED_FORMAT_VERSION);
    rejected(valid.replace(",USD,", ",XXX,"), RejectReason.UNKNOWN_CURRENCY);
    rejected(valid.replace("2026-12-28,USD", "2026-13-28,USD"), RejectReason.MALFORMED_HEADER);
    rejected(valid.replace("ACC-1", "ACC 1"), RejectReason.MALFORMED_HEADER);
    rejected(valid.replace(",USD,0\n", ",USD,0.00\n"), RejectReason.MALFORMED_HEADER);
    rejected(valid.replace("amount_minor", "amount"), RejectReason.MALFORMED_COLUMNS);
  }

  @Test
  void rejectsTheWholeFileForAnyMalformedLine() {
    rejected(
        statement(0, List.of(DEPOSIT, "2026-12-28,BANK-2,=HYPERLINK(1),-1,FEE")),
        RejectReason.LINE_PARSE_ERROR);
    rejected(statement(0, List.of("2026-12-28,BANK-2,ZERO,0,FEE")), RejectReason.LINE_PARSE_ERROR);
    rejected(statement(0, List.of("2026-12-28,BANK 2,SPACE,1,FEE")), RejectReason.LINE_PARSE_ERROR);
    rejected(statement(0, List.of("2026-12-28,BANK-2,PLUS,+5,FEE")), RejectReason.LINE_PARSE_ERROR);
    rejected(statement(0, List.of("2026-13-01,BANK-2,DATE,5,FEE")), RejectReason.LINE_PARSE_ERROR);
    rejected(
        statement(0, List.of(DEPOSIT)).replace("D,2026-12-28,", "D,2026-12-28,X,"),
        RejectReason.LINE_PARSE_ERROR);
  }

  @Test
  void findsRepeatedBankReferences() {
    ParsedFile file =
        BankStatementParser.parse(bytes(statement(0, List.of(DEPOSIT, DEPOSIT, FEE))), CURRENCIES);
    @SuppressWarnings("unchecked")
    List<ParsedFile.StatementLine> lines = (List<ParsedFile.StatementLine>) file.lines();
    assertThat(BankStatementParser.repeatedReferences(lines)).containsExactly("BANK-1");
  }
}
