package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.reconciliation.domain.RuleSet;
import io.ledgerline.simulator.ReferenceDegradation;
import io.ledgerline.simulator.SettlementReportGenerator;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.LocalDate;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.postgresql.util.PSQLException;
import tools.jackson.databind.JsonNode;

/**
 * Lines whose reference leads nowhere: matched automatically under mutual uniqueness and posted as
 * an exact-key match would be, or classified AMBIGUOUS_MATCH with their candidates stored and no
 * money moved.
 */
class DegradedMatchingIT extends ReconciliationTestSupport {

  private static String ref(UUID ledgerId, int n) {
    return "DG" + ledgerId.toString().substring(0, 8) + "-" + n;
  }

  private static List<String[]> lines(UUID fileId) {
    return rows(
            "SELECT classification, coalesce(matched_batch_id::text, ''),"
                + " coalesce(matched_payout_id::text, '') FROM ledger.bank_statement_lines"
                + " WHERE file_id = ? ORDER BY line_no",
            fileId)
        .stream()
        .map(r -> r.split("\\|", -1))
        .toList();
  }

  private static String batchOf(UUID ledgerId, String integration) {
    return text(
        "SELECT b.id::text FROM ledger.settlement_batches b"
            + " JOIN ledger.processor_integrations g ON g.id = b.integration_id"
            + " WHERE b.ledger_id = '"
            + ledgerId
            + "' AND g.code = ?",
        integration);
  }

  private static List<String> candidates(UUID ledgerId) {
    return rows(
        "SELECT c.pass || ':' || c.subject_type || ':' || array_to_string(c.subject_ids, ',')"
            + " || ':' || c.rule_set_version || ':' || (c.score ->> 'reverse_candidate_lines')"
            + " FROM ledger.reconciliation_match_candidates c"
            + " JOIN ledger.reconciliation_breaks b ON b.id = c.break_id"
            + " WHERE b.ledger_id = ? ORDER BY b.line_id, c.rank",
        ledgerId);
  }

  @Test
  void mutuallyUniqueLinesMatchAndAMergedDepositGetsAManyToOneCandidate() {
    MultiBatchLedger ledger =
        multiBatchLedger(
            "DGA", List.of(List.of("100.00"), List.of("70.00"), List.of("40.00")), true);
    UUID ledgerId = ledger.setup().ledgerId();
    LocalDate date = ledger.date();
    Map<Long, UUID> payoutByAmount = new java.util.HashMap<>();
    paidPayouts(ledgerId).forEach(p -> payoutByAmount.put(p.amountMinor(), p.payoutId()));
    String typo = payoutByAmount.get(7_000L).toString();
    typo = (typo.charAt(0) == 'a' ? "b" : "a") + typo.substring(1);
    long opening = 50_000;

    JsonNode file =
        uploaded(
            ledgerId,
            "BANK_STATEMENT",
            BANK,
            statement(
                "USD",
                date,
                opening,
                List.of(
                    date + "," + ref(ledgerId, 1) + ",SETTLEMENT,10000,",
                    date + "," + ref(ledgerId, 2) + ",PAYOUT,-7000,PAYOUT:" + typo,
                    date + "," + ref(ledgerId, 3) + ",SETTLEMENT,11000,STL:DGA",
                    date
                        + ","
                        + ref(ledgerId, 4)
                        + ",PAYOUT,-10000,PAYOUT:"
                        + payoutByAmount.get(10_000L))));

    assertThat(file.path("status").asString()).as(file.toString()).isEqualTo("RECONCILED");
    List<String[]> lines = lines(fileId(file));
    assertThat(lines.get(0)).containsExactly("DEPOSIT_MATCHED", batchOf(ledgerId, "DGA-1"), "");
    assertThat(lines.get(1))
        .containsExactly("PAYOUT_MATCHED", "", payoutByAmount.get(7_000L).toString());
    assertThat(lines.get(2)[0]).isEqualTo("AMBIGUOUS_MATCH");
    assertThat(lines.get(3)[0]).isEqualTo("PAYOUT_MATCHED");
    String merged =
        text(
            "SELECT string_agg(id::text, ',' ORDER BY settlement_date, id::text)"
                + " FROM ledger.settlement_batches WHERE id IN ('"
                + batchOf(ledgerId, "DGA-2")
                + "', '"
                + batchOf(ledgerId, "DGA-3")
                + "') AND ledger_id = ?",
            ledgerId);
    assertThat(candidates(ledgerId))
        .containsExactly("MANY_TO_ONE:SETTLEMENT_BATCH:" + merged + ":" + RuleSet.VERSION + ":0");
    assertThat(transactions(ledgerId, "BANK_DEPOSIT")).isEqualTo(1);
    assertThat(transactions(ledgerId, "PAYOUT_CLEARED")).isEqualTo(2);
    assertThat(postedBalance(ledger.setup().bankCash())).isEqualTo(10_000 - 7_000 - 10_000);
    assertThat(openBreakKinds(ledgerId)).containsExactly("AMBIGUOUS_MATCH");
    assertVerifiesClean(ledgerId);
  }

  @Test
  void twoLinesThatCouldBeOneDepositAreAmbiguousAndAnOpenAmbiguityBlocksALaterMatch() {
    MultiBatchLedger ledger = multiBatchLedger("DGB", List.of(List.of("50.00")), false);
    UUID ledgerId = ledger.setup().ledgerId();
    LocalDate date = ledger.date();
    String batch = batchOf(ledgerId, "DGB-1");

    JsonNode first =
        uploaded(
            ledgerId,
            "BANK_STATEMENT",
            BANK,
            statement(
                "USD",
                date,
                0,
                List.of(
                    date + "," + ref(ledgerId, 1) + ",SETTLEMENT,5000,",
                    date + "," + ref(ledgerId, 2) + ",TRANSFER,5000,REF-1")));

    assertThat(first.path("status").asString()).as(first.toString()).isEqualTo("RECONCILED");
    assertThat(classifications("bank_statement_lines", fileId(first)))
        .containsExactly("AMBIGUOUS_MATCH", "AMBIGUOUS_MATCH");
    assertThat(candidates(ledgerId))
        .containsExactly(
            "COMPOSITE:SETTLEMENT_BATCH:" + batch + ":" + RuleSet.VERSION + ":2",
            "COMPOSITE:SETTLEMENT_BATCH:" + batch + ":" + RuleSet.VERSION + ":2");
    assertThat(bankTransactions(ledgerId)).isZero();
    assertThat(openBreakKinds(ledgerId)).containsExactly("AMBIGUOUS_MATCH", "AMBIGUOUS_MATCH");

    LocalDate next = UTC_CALENDAR.nextBusinessDay(date);
    JsonNode second =
        uploaded(
            ledgerId,
            "BANK_STATEMENT",
            BANK,
            statement(
                "USD", next, 10_000, List.of(next + "," + ref(ledgerId, 3) + ",SETTLEMENT,5000,")));

    assertThat(classifications("bank_statement_lines", fileId(second)))
        .containsExactly("AMBIGUOUS_MATCH");
    assertThat(bankTransactions(ledgerId)).isZero();
    assertThat(openBreakKinds(ledgerId)).doesNotContain("CASH_BALANCE_DIFFERENCE");
    assertVerifiesClean(ledgerId);
  }

  @Test
  void degradedReportReferencesMatchUniqueItemsAndQueueEqualOnes() {
    MultiBatchLedger ledger =
        multiBatchLedger("DGR", List.of(List.of("12.34", "56.78", "20.00", "20.00")), false);
    UUID ledgerId = ledger.setup().ledgerId();
    SettlementReportGenerator.Report report =
        new SettlementReportGenerator()
            .generate(
                operationsOf(SIM_A, ledger.payments().get("DGR-1")),
                simulatorTerms("USD", 0, 0),
                ledger.date(),
                "DGR-REPORT",
                3,
                Map.of(),
                Map.of(ReferenceDegradation.TYPO, 1.0));
    assertThat(report.degradations().lines()).hasSize(4);

    JsonNode file = uploaded(ledgerId, "SETTLEMENT_REPORT", "DGR-1", report.csv());

    assertThat(file.path("status").asString()).as(file.toString()).isEqualTo("RECONCILED");
    assertThat(classifications("settlement_report_lines", fileId(file)))
        .containsExactlyInAnyOrder("MATCHED", "MATCHED", "AMBIGUOUS_MATCH", "AMBIGUOUS_MATCH");
    assertThat(
            rows(
                "SELECT count(*) FROM ledger.reconciliation_match_candidates c"
                    + " JOIN ledger.reconciliation_breaks b ON b.id = c.break_id"
                    + " WHERE b.ledger_id = ? GROUP BY c.break_id",
                ledgerId))
        .containsExactly("2", "2");
    assertThat(openBreakKinds(ledgerId)).containsExactly("AMBIGUOUS_MATCH", "AMBIGUOUS_MATCH");
    assertVerifiesClean(ledgerId);
  }

  private static void owner(String... statements) throws SQLException {
    try (Connection connection = connectAsOwner()) {
      connection.setAutoCommit(false);
      try (Statement statement = connection.createStatement()) {
        for (String sql : statements) {
          statement.execute(sql);
        }
        connection.commit();
      } catch (SQLException e) {
        connection.rollback();
        throw e;
      }
    }
  }

  private static void rejected(String sqlState, String... statements) {
    assertThatThrownBy(() -> owner(statements))
        .isInstanceOfSatisfying(
            PSQLException.class,
            e -> assertThat(e.getSQLState()).as(e.getMessage()).isEqualTo(sqlState));
  }

  @Test
  void anAmbiguousBreakCommitsOnlyWithItsCandidatesAndCandidatesNeverChange() {
    MultiBatchLedger ledger = multiBatchLedger("DGD", List.of(List.of("30.00")), false);
    UUID ledgerId = ledger.setup().ledgerId();
    LocalDate date = ledger.date();
    uploaded(
        ledgerId,
        "BANK_STATEMENT",
        BANK,
        statement(
            "USD",
            date,
            0,
            List.of(
                date + "," + ref(ledgerId, 1) + ",SETTLEMENT,3000,",
                date + "," + ref(ledgerId, 2) + ",SETTLEMENT,3000,",
                date + "," + ref(ledgerId, 3) + ",TRANSFER,999,")));
    String ambiguous =
        text(
            "SELECT id::text FROM ledger.reconciliation_breaks WHERE ledger_id = ?"
                + " AND kind = 'AMBIGUOUS_MATCH' ORDER BY line_id LIMIT 1",
            ledgerId);
    String unexpected =
        text(
            "SELECT id::text FROM ledger.reconciliation_breaks WHERE ledger_id = ?"
                + " AND kind = 'UNEXPECTED_CREDIT'",
            ledgerId);
    String where = " WHERE break_id = '" + ambiguous + "'";

    rejected(
        "LL160",
        "SET CONSTRAINTS ledger.reconciliation_breaks_ambiguous_candidates IMMEDIATE",
        "INSERT INTO ledger.reconciliation_breaks (id, ledger_id, currency, file_kind, kind,"
            + " file_id, line_id, subject_type, subject_id, dedupe_key, rule_set_version)"
            + " SELECT gen_random_uuid(), ledger_id, currency, file_kind, kind, file_id, line_id,"
            + " subject_type, subject_id, 'forged-ambiguous', rule_set_version"
            + " FROM ledger.reconciliation_breaks WHERE id = '"
            + ambiguous
            + "'");
    rejected("LL160", "UPDATE ledger.reconciliation_match_candidates SET rank = 9" + where);
    rejected("LL160", "DELETE FROM ledger.reconciliation_match_candidates" + where);
    assertThatThrownBy(() -> owner("TRUNCATE ledger.reconciliation_match_candidates"))
        .isInstanceOf(PSQLException.class);
    rejected(
        "LL160",
        "INSERT INTO ledger.reconciliation_match_candidates (id, break_id, rank, pass,"
            + " subject_type, subject_ids, amount_minor, score, rule_set_version)"
            + " SELECT gen_random_uuid(), '"
            + unexpected
            + "', 1, pass, subject_type, subject_ids, amount_minor, score, rule_set_version"
            + " FROM ledger.reconciliation_match_candidates"
            + where);
    rejected(
        "LL160",
        "INSERT INTO ledger.reconciliation_match_candidates (id, break_id, rank, pass,"
            + " subject_type, subject_ids, amount_minor, score, rule_set_version)"
            + " SELECT gen_random_uuid(), break_id, 2, 'MANY_TO_ONE', subject_type,"
            + " subject_ids || subject_ids, amount_minor, score, rule_set_version"
            + " FROM ledger.reconciliation_match_candidates"
            + where);
  }
}
