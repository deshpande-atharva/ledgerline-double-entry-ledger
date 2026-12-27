package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.security.Scope;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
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
import org.springframework.beans.factory.annotation.Autowired;
import tools.jackson.databind.JsonNode;

/**
 * Protected adjustments, write-offs and manual matches take effect only when a second key approves
 * them, exactly once, and the database refuses every path around the approval.
 */
class ApprovalWorkflowIT extends ReconciliationTestSupport {

  @Autowired MeterRegistry registry;

  private String approver() {
    return issueKey(Scope.LEDGER_READ, Scope.LEDGER_APPROVE);
  }

  private Response propose(UUID ledgerId, String token, String key, String body) {
    return postIdempotent("/v1/ledgers/" + ledgerId + "/approval-requests", token, key, body);
  }

  private Response decide(String requestId, String token, String verb) {
    return postIdempotent(
        "/v1/approval-requests/" + requestId + "/" + verb,
        token,
        UUID.randomUUID().toString(),
        "{\"note\":\"checked\"}");
  }

  private static String suspense(UUID ledgerId) {
    return text(
        "SELECT id::text FROM ledger.accounts WHERE ledger_id = ? AND code = 'SUSPENSE'", ledgerId);
  }

  private static String adjustment(String debit, String credit, String amount) {
    return """
    {"action":"ADJUSTMENT","reason":"bank correction","adjustment":{"description":"bank correction",\
    "entries":[\
    {"accountId":"%s","direction":"DEBIT","amount":{"amount":"%s","currency":"USD"}},\
    {"accountId":"%s","direction":"CREDIT","amount":{"amount":"%s","currency":"USD"}}]}}\
    """
        .formatted(debit, amount, credit, amount);
  }

  private static long events(UUID requestId, String type) {
    return count(
        "SELECT count(*) FROM ledger.outbox_events WHERE aggregate_id = ? AND event_type = '"
            + type
            + "'",
        requestId);
  }

  private static void owner(String... statements) throws SQLException {
    try (Connection connection = connectAsOwner()) {
      connection.setAutoCommit(false);
      try (Statement statement = connection.createStatement()) {
        for (String sql : statements) {
          statement.execute(sql);
        }
        connection.commit();
      } finally {
        connection.rollback();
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
  void aManualMatchPostsBankCashOnceWhenASecondKeyApprovesIt() {
    MultiBatchLedger ledger = multiBatchLedger("APM", List.of(List.of("50.00")), false);
    UUID ledgerId = ledger.setup().ledgerId();
    LocalDate date = ledger.date();
    JsonNode file =
        uploaded(
            ledgerId,
            "BANK_STATEMENT",
            BANK,
            statement(
                "USD",
                date,
                0,
                List.of(date + ",APM-1,SETTLEMENT,5000,", date + ",APM-2,TRANSFER,5000,REF-1")));
    assertThat(classifications("bank_statement_lines", fileId(file)))
        .containsExactly("AMBIGUOUS_MATCH", "AMBIGUOUS_MATCH");
    List<JsonNode> ambiguous =
        stream(breaks(ledgerId, "?open=true"))
            .filter(b -> b.path("kind").asString().equals("AMBIGUOUS_MATCH"))
            .toList();
    assertThat(ambiguous).hasSize(2);
    String breakId = ambiguous.get(0).path("id").asString();

    Response candidates = get("/v1/reconciliation-breaks/" + breakId + "/candidates", admin);
    assertThat(candidates.status()).as(candidates.text()).isEqualTo(200);
    JsonNode candidate = candidates.json().path("items").get(0);
    assertThat(candidate.path("pass").asString()).isEqualTo("COMPOSITE");
    String candidateId = candidate.path("id").asString();

    String maker = issueKey(Scope.LEDGER_READ, Scope.LEDGER_ADMIN, Scope.LEDGER_APPROVE);
    String key = UUID.randomUUID().toString();
    String body =
        "{\"candidateId\":\"%s\",\"reason\":\"same amount, same day\"}".formatted(candidateId);
    String path = "/v1/reconciliation-breaks/" + breakId + "/manual-match-requests";
    Response proposed = postIdempotent(path, maker, key, body);
    assertThat(proposed.status()).as(proposed.text()).isEqualTo(201);
    String requestId = proposed.json().path("id").asString();
    assertThat(proposed.json().path("action").asString()).isEqualTo("MANUAL_MATCH");
    Response replay = postIdempotent(path, maker, key, body);
    assertThat(replay.status()).isEqualTo(201);
    assertThat(replay.json().path("id").asString()).isEqualTo(requestId);
    assertThat(postIdempotent(path, maker, UUID.randomUUID().toString(), body).code())
        .isEqualTo("APPROVAL_REQUEST_EXISTS");
    assertThat(bankTransactions(ledgerId)).isZero();

    double separationBackstops = backstops("approval_requests_separation");
    Response self = decide(requestId, maker, "approve");
    assertThat(self.status()).as(self.text()).isEqualTo(403);
    assertThat(self.code()).isEqualTo("SELF_APPROVAL_FORBIDDEN");
    assertThat(backstops("approval_requests_separation"))
        .as("refused by the service before the database")
        .isEqualTo(separationBackstops);
    Response readOnly = decide(requestId, issueKey(Scope.LEDGER_READ), "approve");
    assertThat(readOnly.status()).isEqualTo(403);

    Response approved = decide(requestId, approver(), "approve");
    assertThat(approved.status()).as(approved.text()).isEqualTo(200);
    assertThat(approved.json().path("status").asString()).isEqualTo("EXECUTED");
    String lineId = approved.json().path("executedMatchId").asString();
    assertThat(
            text(
                "SELECT classification || ':' || coalesce(matched_batch_id::text, '')"
                    + " FROM ledger.bank_statement_lines WHERE id = ?::uuid",
                lineId))
        .isEqualTo("DEPOSIT_MATCHED:" + candidate.path("subjectIds").get(0).asString());
    assertThat(bankTransactions(ledgerId)).isEqualTo(1);
    assertThat(postedBalance(ledger.setup().bankCash())).isEqualTo(5_000);
    JsonNode resolved =
        get("/v1/ledgers/" + ledgerId + "/reconciliation-breaks/" + breakId, admin).json();
    assertThat(resolved.path("resolution").asString()).isEqualTo("MATCHED_MANUALLY");
    assertThat(resolved.path("approvalRequestId").asString()).isEqualTo(requestId);
    assertThat(decide(requestId, approver(), "approve").code())
        .isEqualTo("APPROVAL_REQUEST_DECIDED");
    assertThat(events(UUID.fromString(requestId), "ApprovalRequested")).isEqualTo(1);
    assertThat(events(UUID.fromString(requestId), "ApprovalDecided")).isEqualTo(1);

    String otherBreak = ambiguous.get(1).path("id").asString();
    String otherCandidate =
        get("/v1/reconciliation-breaks/" + otherBreak + "/candidates", admin)
            .json()
            .path("items")
            .get(0)
            .path("id")
            .asString();
    Response second =
        postIdempotent(
            "/v1/reconciliation-breaks/" + otherBreak + "/manual-match-requests",
            admin,
            UUID.randomUUID().toString(),
            "{\"candidateId\":\"%s\",\"reason\":\"the same batch again\"}"
                .formatted(otherCandidate));
    Response outcome =
        second.status() == 201
            ? decide(second.json().path("id").asString(), approver(), "approve")
            : second;
    assertThat(outcome.status()).as(outcome.text()).isEqualTo(422);
    assertThat(outcome.code()).isEqualTo("MANUAL_MATCH_NOT_POSSIBLE");
    assertThat(bankTransactions(ledgerId)).isEqualTo(1);
    assertVerifiesClean(ledgerId);
  }

  @Test
  void aProtectedAdjustmentNeedsAnApprovalAndConcurrentApprovalsExecuteItOnce() throws Exception {
    MultiBatchLedger ledger = multiBatchLedger("APA", List.of(List.of("10.00")), false);
    UUID ledgerId = ledger.setup().ledgerId();
    String bankCash = ledger.setup().bankCash().toString();
    String suspense = suspense(ledgerId);

    double protectionBackstops = backstops("LL170");
    Response direct =
        postTransaction(
            ledgerId,
            admin,
            UUID.randomUUID().toString(),
            """
            {"kind":"ADJUSTMENT","reason":"bank correction","entries":[\
            {"accountId":"%s","direction":"DEBIT","amount":{"amount":"3.00","currency":"USD"}},\
            {"accountId":"%s","direction":"CREDIT","amount":{"amount":"3.00","currency":"USD"}}]}\
            """
                .formatted(bankCash, suspense));
    assertThat(direct.status()).as(direct.text()).isEqualTo(422);
    assertThat(direct.code()).isEqualTo("ADJUSTMENT_REQUIRES_APPROVAL");
    assertThat(backstops("LL170"))
        .as("refused by the service before the database")
        .isEqualTo(protectionBackstops);

    Response proposed =
        propose(
            ledgerId, admin, UUID.randomUUID().toString(), adjustment(bankCash, suspense, "3.00"));
    assertThat(proposed.status()).as(proposed.text()).isEqualTo(201);
    String requestId = proposed.json().path("id").asString();
    Response listed =
        get("/v1/ledgers/" + ledgerId + "/approval-requests?status=PROPOSED", approver());
    assertThat(listed.status()).as(listed.text()).isEqualTo(200);
    assertThat(stream(listed.json().path("items")).map(i -> i.path("id").asString()))
        .contains(requestId);

    int threads = 8;
    List<String> approvers = new ArrayList<>();
    for (int i = 0; i < threads; i++) {
      approvers.add(approver());
    }
    CountDownLatch start = new CountDownLatch(1);
    ExecutorService pool = Executors.newFixedThreadPool(threads);
    List<Future<Response>> futures = new ArrayList<>();
    try {
      for (String token : approvers) {
        futures.add(
            pool.submit(() -> {
              start.await();
              return decide(requestId, token, "approve");
            }));
      }
      start.countDown();
      List<String> outcomes = new ArrayList<>();
      for (Future<Response> f : futures) {
        Response r = f.get(60, TimeUnit.SECONDS);
        outcomes.add(
            r.status() + " " + (r.status() == 200 ? r.json().path("status").asString() : r.code()));
      }
      assertThat(outcomes).filteredOn(o -> o.equals("200 EXECUTED")).hasSize(1);
      assertThat(outcomes)
          .filteredOn(o -> !o.equals("200 EXECUTED"))
          .containsOnly("409 APPROVAL_REQUEST_DECIDED");
    } finally {
      pool.shutdownNow();
    }

    assertThat(
            count(
                "SELECT count(*) FROM ledger.ledger_transactions WHERE approval_request_id = ?",
                UUID.fromString(requestId)))
        .isEqualTo(1);
    JsonNode executed = get("/v1/approval-requests/" + requestId, admin).json();
    assertThat(executed.path("status").asString()).isEqualTo("EXECUTED");
    assertThat(executed.path("decidedBy").asString())
        .isNotEqualTo(executed.path("requestedBy").asString());
    assertVerifiesClean(ledgerId);
  }

  @Test
  void aRejectedRequestHasNoEffectAndCannotBeApprovedLater() {
    MultiBatchLedger ledger = multiBatchLedger("APR", List.of(List.of("10.00")), false);
    UUID ledgerId = ledger.setup().ledgerId();
    String bankCash = ledger.setup().bankCash().toString();
    Response proposed =
        propose(
            ledgerId,
            admin,
            UUID.randomUUID().toString(),
            adjustment(bankCash, suspense(ledgerId), "1.00"));
    String requestId = proposed.json().path("id").asString();

    Response rejected = decide(requestId, approver(), "reject");
    assertThat(rejected.status()).as(rejected.text()).isEqualTo(200);
    assertThat(rejected.json().path("status").asString()).isEqualTo("REJECTED");
    assertThat(decide(requestId, approver(), "approve").code())
        .isEqualTo("APPROVAL_REQUEST_DECIDED");
    assertThat(
            count(
                "SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = ?"
                    + " AND kind = 'ADJUSTMENT'",
                ledgerId))
        .isZero();
    assertThat(events(UUID.fromString(requestId), "ApprovalDecided")).isEqualTo(1);
    assertThat(
            propose(
                    ledgerId,
                    admin,
                    UUID.randomUUID().toString(),
                    "{\"action\":\"ADJUSTMENT\"," + "\"reason\":\"x\"}")
                .code())
        .isEqualTo("INVALID_APPROVAL_REQUEST");
    assertThat(get("/v1/approval-requests/" + UUID.randomUUID(), admin).status()).isEqualTo(404);
  }

  @Test
  void theDatabaseRefusesSelfApprovalAndAdjustmentsAroundAnApproval() {
    MultiBatchLedger ledger = multiBatchLedger("APD", List.of(List.of("10.00")), false);
    UUID ledgerId = ledger.setup().ledgerId();
    String bankCash = ledger.setup().bankCash().toString();
    String suspense = suspense(ledgerId);
    String requestId =
        propose(
                ledgerId,
                admin,
                UUID.randomUUID().toString(),
                adjustment(bankCash, suspense, "2.00"))
            .json()
            .path("id")
            .asString();

    rejected(
        "23514",
        "UPDATE ledger.approval_requests SET status = 'REJECTED', decided_at = now(),"
            + " decided_by_api_key_id = requested_by_api_key_id, decision_note = 'self'"
            + " WHERE id = '"
            + requestId
            + "'");
    rejected("LL171", "DELETE FROM ledger.approval_requests WHERE id = '" + requestId + "'");
    rejected(
        "LL171",
        "UPDATE ledger.approval_requests SET reason = 'changed' WHERE id = '" + requestId + "'");

    String txn = UUID.randomUUID().toString();
    String insertTxn =
        "INSERT INTO ledger.ledger_transactions (id, ledger_id, description, kind, status,"
            + " reason, effective_at, created_by_api_key_id) SELECT '"
            + txn
            + "', ledger_id, 'forged', 'ADJUSTMENT', 'POSTED', 'forged', now(),"
            + " requested_by_api_key_id FROM ledger.approval_requests WHERE id = '"
            + requestId
            + "'";
    rejected(
        "LL170",
        insertTxn,
        entry(txn, ledgerId, bankCash, "DEBIT"),
        entry(txn, ledgerId, suspense, "CREDIT"),
        "SET CONSTRAINTS ledger.ledger_transactions_protected_adjustment IMMEDIATE");
    rejected(
        "LL170",
        insertTxn
            .replace("created_by_api_key_id)", "created_by_api_key_id, approval_request_id)")
            .replace("requested_by_api_key_id FROM", "requested_by_api_key_id, id FROM"),
        "SET CONSTRAINTS ledger.ledger_transactions_protected_adjustment IMMEDIATE");
  }

  private static String entry(String txn, UUID ledgerId, String account, String direction) {
    return "INSERT INTO ledger.entries (id, transaction_id, ledger_id, account_id, currency,"
        + " direction, amount_minor, status, effective_at, account_version)"
        + " SELECT gen_random_uuid(), '"
        + txn
        + "', '"
        + ledgerId
        + "', '"
        + account
        + "', 'USD', '"
        + direction
        + "', 200, 'POSTED', t.effective_at, b.version + 1"
        + " FROM ledger.ledger_transactions t, ledger.account_balances b"
        + " WHERE t.id = '"
        + txn
        + "' AND b.account_id = '"
        + account
        + "'";
  }

  private double backstops(String constraint) {
    return registry
        .find("ledger.database.backstop.rejections")
        .tag("constraint", constraint)
        .counters()
        .stream()
        .mapToDouble(Counter::count)
        .sum();
  }
}
