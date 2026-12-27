package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.security.Scope;
import com.ledgerline.verification.VerificationRun;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import org.junit.jupiter.api.Test;
import org.postgresql.util.PSQLException;
import tools.jackson.databind.JsonNode;

/**
 * A deposit line that merges several settlement batches is matched manually, through an approval,
 * to its many-to-one candidate: bank cash is posted once for the line, each batch is recorded
 * against the line at most once, and no other line can then match any of them.
 */
class MultiSubjectManualMatchIT extends ReconciliationTestSupport {

  private record Merged(MultiBatchLedger ledger, UUID ledgerId, List<String> breakIds) {}

  /**
   * Three batches of 100.00, 70.00 and 40.00 and a statement whose {@code lines} unreferenced
   * credits of 110.00 each can only be the 70.00 and 40.00 batches together.
   */
  private Merged merged(String prefix, int lines) {
    MultiBatchLedger ledger =
        multiBatchLedger(
            prefix, List.of(List.of("100.00"), List.of("70.00"), List.of("40.00")), false);
    UUID ledgerId = ledger.setup().ledgerId();
    LocalDate date = ledger.date();
    List<String> statementLines = new ArrayList<>();
    for (int i = 1; i <= lines; i++) {
      statementLines.add(date + "," + prefix + "-L" + i + ",SETTLEMENT,11000,");
    }
    JsonNode file =
        uploaded(ledgerId, "BANK_STATEMENT", BANK, statement("USD", date, 0, statementLines));
    assertThat(file.path("status").asString()).as(file.toString()).isEqualTo("RECONCILED");
    List<String> breakIds =
        stream(breaks(ledgerId, "?open=true"))
            .filter(b -> b.path("kind").asString().equals("AMBIGUOUS_MATCH"))
            .map(b -> b.path("id").asString())
            .toList();
    assertThat(breakIds).hasSize(lines);
    return new Merged(ledger, ledgerId, breakIds);
  }

  private JsonNode onlyCandidate(String breakId) {
    JsonNode items = get("/v1/reconciliation-breaks/" + breakId + "/candidates", admin).json();
    assertThat(items.path("items").size()).as(items.toString()).isEqualTo(1);
    JsonNode candidate = items.path("items").get(0);
    assertThat(candidate.path("pass").asString()).isEqualTo("MANY_TO_ONE");
    assertThat(candidate.path("subjectIds").size()).isEqualTo(2);
    return candidate;
  }

  private String propose(String breakId) {
    Response proposed =
        postIdempotent(
            "/v1/reconciliation-breaks/" + breakId + "/manual-match-requests",
            admin,
            UUID.randomUUID().toString(),
            "{\"candidateId\":\"%s\",\"reason\":\"one deposit for two batches\"}"
                .formatted(onlyCandidate(breakId).path("id").asString()));
    assertThat(proposed.status()).as(proposed.text()).isEqualTo(201);
    return proposed.json().path("id").asString();
  }

  private Response approve(String requestId) {
    return postIdempotent(
        "/v1/approval-requests/" + requestId + "/approve",
        issueKey(Scope.LEDGER_READ, Scope.LEDGER_APPROVE),
        UUID.randomUUID().toString(),
        "{\"note\":\"checked against the processor report\"}");
  }

  private static List<String> subjects(UUID ledgerId) {
    return rows(
        "SELECT s.subject_type || ':' || s.amount_minor FROM ledger.bank_statement_line_subjects s"
            + " JOIN ledger.bank_statement_lines l ON l.id = s.line_id"
            + " JOIN ledger.inbound_files f ON f.id = l.file_id"
            + " WHERE f.ledger_id = ? ORDER BY s.amount_minor",
        ledgerId);
  }

  private static String requestStatus(String requestId) {
    return text("SELECT status FROM ledger.approval_requests WHERE id = ?::uuid", requestId);
  }

  @Test
  void aManyToOneCandidateIsMatchedThroughAnApprovalWithOneBankPostingForTheLine() {
    Merged m = merged("MSA", 1);
    String breakId = m.breakIds().getFirst();
    JsonNode candidate = onlyCandidate(breakId);

    Response approved = approve(propose(breakId));

    assertThat(approved.status()).as(approved.text()).isEqualTo(200);
    assertThat(approved.json().path("status").asString()).isEqualTo("EXECUTED");
    String lineId = approved.json().path("executedMatchId").asString();
    assertThat(
            text(
                "SELECT classification || ':' || coalesce(matched_batch_id::text, '-')"
                    + " FROM ledger.bank_statement_lines WHERE id = ?::uuid",
                lineId))
        .isEqualTo("DEPOSIT_MATCHED:-");
    assertThat(subjects(m.ledgerId()))
        .containsExactly("SETTLEMENT_BATCH:4000", "SETTLEMENT_BATCH:7000");
    assertThat(
            rows(
                "SELECT s.subject_id::text FROM ledger.bank_statement_line_subjects s"
                    + " WHERE s.line_id = ?::uuid ORDER BY 1",
                lineId))
        .containsExactlyInAnyOrder(
            candidate.path("subjectIds").get(0).asString(),
            candidate.path("subjectIds").get(1).asString());
    assertThat(bankTransactions(m.ledgerId())).isEqualTo(1);
    assertThat(postedBalance(m.ledger().setup().bankCash())).isEqualTo(11_000);
    JsonNode resolved =
        get("/v1/ledgers/" + m.ledgerId() + "/reconciliation-breaks/" + breakId, admin).json();
    assertThat(resolved.path("resolution").asString()).isEqualTo("MATCHED_MANUALLY");
    assertVerifiesClean(m.ledgerId());
  }

  @Test
  void aSubjectAlreadyMatchedByAnotherLineIsNotMatchedAgain() {
    Merged m = merged("MSB", 2);
    assertThat(approve(propose(m.breakIds().get(0))).json().path("status").asString())
        .isEqualTo("EXECUTED");

    String second = propose(m.breakIds().get(1));
    Response refused = approve(second);

    assertThat(refused.status()).as(refused.text()).isEqualTo(422);
    assertThat(refused.code()).isEqualTo("MANUAL_MATCH_NOT_POSSIBLE");
    assertThat(requestStatus(second)).isEqualTo("PROPOSED");
    assertThat(subjects(m.ledgerId())).hasSize(2);
    assertThat(bankTransactions(m.ledgerId())).isEqualTo(1);
    assertVerifiesClean(m.ledgerId());
  }

  @Test
  void concurrentApprovalsOfOverlappingSubjectSetsMatchEachSubjectOnce() throws Exception {
    Merged m = merged("MSC", 2);
    List<String> requests = List.of(propose(m.breakIds().get(0)), propose(m.breakIds().get(1)));
    CountDownLatch start = new CountDownLatch(1);
    ExecutorService pool = Executors.newFixedThreadPool(2);
    List<String> outcomes = new ArrayList<>();
    try {
      List<Future<Response>> futures = new ArrayList<>();
      for (String request : requests) {
        futures.add(
            pool.submit(() -> {
              start.await();
              return approve(request);
            }));
      }
      start.countDown();
      for (Future<Response> f : futures) {
        Response r = f.get(60, TimeUnit.SECONDS);
        outcomes.add(
            r.status() + " " + (r.status() == 200 ? r.json().path("status").asString() : r.code()));
      }
    } finally {
      pool.shutdownNow();
    }

    assertThat(outcomes).containsExactlyInAnyOrder("200 EXECUTED", "422 MANUAL_MATCH_NOT_POSSIBLE");
    assertThat(requests.stream().map(MultiSubjectManualMatchIT::requestStatus))
        .containsExactlyInAnyOrder("EXECUTED", "PROPOSED");
    assertThat(subjects(m.ledgerId()))
        .containsExactly("SETTLEMENT_BATCH:4000", "SETTLEMENT_BATCH:7000");
    assertThat(bankTransactions(m.ledgerId())).isEqualTo(1);
    assertThat(openBreakKinds(m.ledgerId())).containsExactly("AMBIGUOUS_MATCH");
    assertVerifiesClean(m.ledgerId());
  }

  @Test
  void theDatabaseRecordsEachSubjectOnceAndOnlyForALineMatchedToIt() throws SQLException {
    Merged m = merged("MSD", 2);
    String lineId = approve(propose(m.breakIds().get(0))).json().path("executedMatchId").asString();
    String otherLine =
        text(
            "SELECT b.line_id::text FROM ledger.reconciliation_breaks b WHERE b.id = ?::uuid",
            m.breakIds().get(1));
    String batch =
        text(
            "SELECT subject_id::text FROM ledger.bank_statement_line_subjects"
                + " WHERE line_id = ?::uuid ORDER BY subject_id LIMIT 1",
            lineId);

    assertRejected(
        "23505",
        "INSERT INTO ledger.bank_statement_line_subjects VALUES ('"
            + otherLine
            + "', 'SETTLEMENT_BATCH', '"
            + batch
            + "', 7000)");
    assertRejected(
        "LL161",
        "INSERT INTO ledger.bank_statement_line_subjects VALUES ('"
            + otherLine
            + "', 'SETTLEMENT_BATCH', '"
            + UUID.randomUUID()
            + "', 11000)",
        "SET CONSTRAINTS ledger.bank_statement_line_subjects_consistent IMMEDIATE");
    assertRejected(
        "LL160",
        "DELETE FROM ledger.bank_statement_line_subjects WHERE line_id = '" + lineId + "'");
    assertVerifiesClean(m.ledgerId());
  }

  @Test
  void theVerifierReportsAMatchedLineWhoseSubjectsNoLongerSumToIt() throws SQLException {
    Merged m = merged("MSE", 1);
    String lineId =
        approve(propose(m.breakIds().getFirst())).json().path("executedMatchId").asString();
    String removed =
        text(
            "SELECT subject_id::text || ',' || amount_minor FROM ledger.bank_statement_line_subjects"
                + " WHERE line_id = ?::uuid ORDER BY amount_minor LIMIT 1",
            lineId);
    String[] parts = removed.split(",");
    String guard =
        "ALTER TABLE ledger.bank_statement_line_subjects TRIGGER bank_statement_line_subjects_guarded";
    try {
      owner(
          guard.replace("TRIGGER", "DISABLE TRIGGER"),
          "DELETE FROM ledger.bank_statement_line_subjects WHERE subject_id = '" + parts[0] + "'",
          guard.replace("TRIGGER", "ENABLE TRIGGER"));

      assertThat(verify(m.ledgerId()).violations())
          .anySatisfy(v -> {
            assertThat(v.invariant()).isEqualTo("INV-46");
            assertThat(v.check()).isEqualTo("statement_line_subjects_consistent");
            assertThat(v.detail())
                .containsEntry("reason", "LINE_SUBJECTS_INCONSISTENT")
                .containsEntry("lineId", lineId)
                .containsEntry("subjects", "1")
                .containsEntry("subjectTotal", "7000")
                .containsEntry("lineAmount", "11000");
          });
    } finally {
      owner(
          "INSERT INTO ledger.bank_statement_line_subjects VALUES ('"
              + lineId
              + "', 'SETTLEMENT_BATCH', '"
              + parts[0]
              + "', "
              + parts[1]
              + ")");
    }
    assertVerifiesClean(m.ledgerId());
  }

  private VerificationRun verify(UUID ledgerId) {
    return verification.run(LedgerId.of(ledgerId), VerificationRun.Trigger.ON_DEMAND, null);
  }

  private static void owner(String... statements) throws SQLException {
    try (Connection owner = connectAsOwner();
        Statement statement = owner.createStatement()) {
      owner.setAutoCommit(false);
      for (String sql : statements) {
        statement.execute(sql);
      }
      owner.commit();
    }
  }

  private static void assertRejected(String sqlState, String... statements) {
    assertThatThrownBy(
            () -> {
              try (Connection owner = connectAsOwner();
                  Statement statement = owner.createStatement()) {
                owner.setAutoCommit(false);
                try {
                  for (String sql : statements) {
                    statement.execute(sql);
                  }
                } finally {
                  owner.rollback();
                }
              }
            })
        .isInstanceOfSatisfying(
            PSQLException.class,
            e -> assertThat(e.getSQLState()).as(e.getMessage()).isEqualTo(sqlState));
  }
}
