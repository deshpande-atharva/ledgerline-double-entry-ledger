package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.domain.ReviewSeverity;
import com.ledgerline.security.Scope;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;

/**
 * The verifier's approval checks find tampering the database would have refused: a protected
 * adjustment whose approval is not executed, a write-off without its executed approval, a request
 * decided by its requester, an ambiguous break without candidates; and the review items for
 * ambiguous breaks waiting too long and requests about to expire.
 */
class ApprovalVerificationIT extends ReconciliationTestSupport {

  @Autowired VerificationService verification;

  private record Ambiguous(UUID ledgerId, List<String> breakIds) {}

  private Ambiguous ambiguousLedger(String prefix) {
    MultiBatchLedger ledger = multiBatchLedger(prefix, List.of(List.of("50.00")), false);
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
                date + "," + prefix + "-1,SETTLEMENT,5000,",
                date + "," + prefix + "-2,TRANSFER,5000,REF-1")));
    List<String> breakIds =
        stream(breaks(ledgerId, "?open=true"))
            .filter(b -> b.path("kind").asString().equals("AMBIGUOUS_MATCH"))
            .map(b -> b.path("id").asString())
            .toList();
    assertThat(breakIds).hasSize(2);
    return new Ambiguous(ledgerId, breakIds);
  }

  private String approve(String requestId) {
    Response approved =
        postIdempotent(
            "/v1/approval-requests/" + requestId + "/approve",
            issueKey(Scope.LEDGER_READ, Scope.LEDGER_APPROVE),
            UUID.randomUUID().toString(),
            null);
    assertThat(approved.status()).as(approved.text()).isEqualTo(200);
    return approved.json().path("status").asString();
  }

  private String proposeAdjustment(UUID ledgerId, String amount) {
    String bankCash =
        text(
            "SELECT id::text FROM ledger.accounts WHERE ledger_id = ? AND currency = 'USD'"
                + " AND system_role = 'BANK_CASH'",
            ledgerId);
    String suspense =
        text(
            "SELECT id::text FROM ledger.accounts WHERE ledger_id = ? AND code = 'SUSPENSE'",
            ledgerId);
    Response proposed =
        postIdempotent(
            "/v1/ledgers/" + ledgerId + "/approval-requests",
            admin,
            UUID.randomUUID().toString(),
            """
            {"action":"ADJUSTMENT","reason":"bank correction","adjustment":{"entries":[\
            {"accountId":"%s","direction":"DEBIT","amount":{"amount":"%s","currency":"USD"}},\
            {"accountId":"%s","direction":"CREDIT","amount":{"amount":"%s","currency":"USD"}}]}}\
            """
                .formatted(bankCash, amount, suspense, amount));
    assertThat(proposed.status()).as(proposed.text()).isEqualTo(201);
    return proposed.json().path("id").asString();
  }

  private static void tamper(List<String> triggers, String... statements) throws SQLException {
    try (Connection owner = connectAsOwner();
        Statement statement = owner.createStatement()) {
      owner.setAutoCommit(false);
      for (String trigger : triggers) {
        String[] parts = trigger.split(" ");
        statement.execute("ALTER TABLE ledger." + parts[0] + " DISABLE TRIGGER " + parts[1]);
      }
      for (String sql : statements) {
        statement.execute(sql);
      }
      for (String trigger : triggers) {
        String[] parts = trigger.split(" ");
        statement.execute("ALTER TABLE ledger." + parts[0] + " ENABLE TRIGGER " + parts[1]);
      }
      owner.commit();
    }
  }

  private VerificationRun verify(UUID ledgerId) {
    return verification.run(LedgerId.of(ledgerId), VerificationRun.Trigger.ON_DEMAND, null);
  }

  private static void assertReported(
      VerificationRun run, String invariant, String check, String reason) {
    assertThat(run.violations())
        .anySatisfy(v -> {
          assertThat(v.invariant()).isEqualTo(invariant);
          assertThat(v.check()).isEqualTo(check);
          assertThat(v.detail()).containsEntry("reason", reason);
        });
  }

  @Test
  void aProtectedAdjustmentWhoseApprovalIsNotExecutedIsReported() throws SQLException {
    Ambiguous a = ambiguousLedger("AVA");
    String requestId = proposeAdjustment(a.ledgerId(), "2.00");
    assertThat(approve(requestId)).isEqualTo("EXECUTED");
    assertThat(verify(a.ledgerId()).violations()).isEmpty();

    tamper(
        List.of(
            "approval_requests approval_requests_guarded",
            "approval_requests approval_requests_consistent",
            "approval_requests approval_requests_event_recorded"),
        "UPDATE ledger.approval_requests SET status = 'REJECTED', executed_transaction_id = NULL,"
            + " executed_at = NULL WHERE id = '"
            + requestId
            + "'");

    VerificationRun run = verify(a.ledgerId());
    assertReported(run, "INV-49", "protected_adjustment_approved", "APPROVAL_NOT_EXECUTED");
  }

  @Test
  void aWriteOffWithoutItsExecutedApprovalIsReported() throws SQLException {
    Ambiguous a = ambiguousLedger("AVW");
    String breakId = a.breakIds().get(0);
    String bankCash =
        text(
            "SELECT id::text FROM ledger.accounts WHERE ledger_id = ? AND currency = 'USD'"
                + " AND system_role = 'BANK_CASH'",
            a.ledgerId());
    String suspense =
        text(
            "SELECT id::text FROM ledger.accounts WHERE ledger_id = ? AND code = 'SUSPENSE'",
            a.ledgerId());
    Response proposed =
        postIdempotent(
            "/v1/ledgers/" + a.ledgerId() + "/approval-requests",
            admin,
            UUID.randomUUID().toString(),
            """
            {"action":"WRITE_OFF","reason":"unidentified credit","breakId":"%s",\
            "adjustment":{"entries":[\
            {"accountId":"%s","direction":"DEBIT","amount":{"amount":"50.00","currency":"USD"}},\
            {"accountId":"%s","direction":"CREDIT","amount":{"amount":"50.00","currency":"USD"}}]}}\
            """
                .formatted(breakId, bankCash, suspense));
    assertThat(proposed.status()).as(proposed.text()).isEqualTo(201);
    assertThat(approve(proposed.json().path("id").asString())).isEqualTo("EXECUTED");
    assertThat(verify(a.ledgerId()).violations()).isEmpty();

    tamper(
        List.of("reconciliation_breaks reconciliation_breaks_guarded"),
        "UPDATE ledger.reconciliation_breaks SET approval_request_id = gen_random_uuid()"
            + " WHERE id = '"
            + breakId
            + "'");

    VerificationRun run = verify(a.ledgerId());
    assertReported(
        run, "INV-50", "approval_resolution_executed", "RESOLUTION_WITHOUT_EXECUTED_APPROVAL");
    assertThat(run.violations())
        .filteredOn(v -> v.invariant().equals("INV-50"))
        .singleElement()
        .satisfies(v ->
            assertThat(v.detail())
                .containsEntry("breakId", breakId)
                .containsEntry("resolution", "WRITTEN_OFF"));
  }

  @Test
  void aRequestDecidedByItsRequesterIsReported() throws SQLException {
    Ambiguous a = ambiguousLedger("AVS");
    String requestId = proposeAdjustment(a.ledgerId(), "1.00");
    Response rejected =
        postIdempotent(
            "/v1/approval-requests/" + requestId + "/reject",
            issueKey(Scope.LEDGER_READ, Scope.LEDGER_APPROVE),
            UUID.randomUUID().toString(),
            null);
    assertThat(rejected.status()).as(rejected.text()).isEqualTo(200);
    String decidedBy =
        text(
            "SELECT decided_by_api_key_id::text FROM ledger.approval_requests WHERE id = ?::uuid",
            requestId);
    try {
      tamper(
          List.of("approval_requests approval_requests_guarded"),
          "ALTER TABLE ledger.approval_requests DROP CONSTRAINT approval_requests_separation",
          "UPDATE ledger.approval_requests SET decided_by_api_key_id = requested_by_api_key_id"
              + " WHERE id = '"
              + requestId
              + "'");

      VerificationRun run = verify(a.ledgerId());
      assertReported(run, "INV-51", "approval_not_decided_by_requester", "DECIDED_BY_REQUESTER");
    } finally {
      tamper(
          List.of("approval_requests approval_requests_guarded"),
          "UPDATE ledger.approval_requests SET decided_by_api_key_id = '"
              + decidedBy
              + "' WHERE id = '"
              + requestId
              + "'",
          "ALTER TABLE ledger.approval_requests DROP CONSTRAINT IF EXISTS"
              + " approval_requests_separation",
          "ALTER TABLE ledger.approval_requests ADD CONSTRAINT approval_requests_separation"
              + " CHECK (decided_by_api_key_id IS NULL"
              + " OR decided_by_api_key_id <> requested_by_api_key_id)");
    }
  }

  @Test
  void anAmbiguousBreakWithoutCandidatesIsReported() throws SQLException {
    Ambiguous a = ambiguousLedger("AVC");
    assertThat(verify(a.ledgerId()).violations()).isEmpty();
    String breakId = a.breakIds().get(1);

    tamper(
        List.of("reconciliation_match_candidates reconciliation_match_candidates_guarded"),
        "DELETE FROM ledger.reconciliation_match_candidates WHERE break_id = '" + breakId + "'");

    VerificationRun run = verify(a.ledgerId());
    assertReported(run, "INV-52", "ambiguous_break_has_candidates", "NO_STORED_CANDIDATE");
  }

  @Test
  void aWaitingAmbiguousBreakAndARequestNearExpiryAreReviewItems() throws SQLException {
    Ambiguous a = ambiguousLedger("AVR");
    String requestId = proposeAdjustment(a.ledgerId(), "1.00");
    assertThat(verify(a.ledgerId()).warnings())
        .extracting(w -> w.check())
        .doesNotContain(ReviewSeverity.AMBIGUOUS_MATCH_OVERDUE, ReviewSeverity.APPROVAL_EXPIRING);
    String breakId = a.breakIds().get(0);

    tamper(
        List.of(
            "reconciliation_breaks reconciliation_breaks_guarded",
            "approval_requests approval_requests_guarded"),
        "UPDATE ledger.reconciliation_breaks SET opened_at = now() - interval '3 days'"
            + " WHERE id = '"
            + breakId
            + "'",
        "UPDATE ledger.approval_requests SET expires_at = now() + interval '1 hour'"
            + " WHERE id = '"
            + requestId
            + "'");

    VerificationRun run = verify(a.ledgerId());
    assertThat(run.violations()).isEmpty();
    assertThat(run.warnings())
        .filteredOn(w -> w.check().equals(ReviewSeverity.AMBIGUOUS_MATCH_OVERDUE))
        .singleElement()
        .satisfies(w -> {
          assertThat(w.severity()).isEqualTo(ReviewSeverity.HIGH);
          assertThat(w.detail())
              .containsEntry("breakId", breakId)
              .containsEntry("reason", "AMBIGUOUS_MATCH_WAITING");
        });
    assertThat(run.warnings())
        .filteredOn(w -> w.check().equals(ReviewSeverity.APPROVAL_EXPIRING))
        .singleElement()
        .satisfies(w -> {
          assertThat(w.severity()).isEqualTo(ReviewSeverity.MEDIUM);
          assertThat(w.detail())
              .containsEntry("approvalRequestId", requestId)
              .containsEntry("action", "ADJUSTMENT");
        });
  }
}
