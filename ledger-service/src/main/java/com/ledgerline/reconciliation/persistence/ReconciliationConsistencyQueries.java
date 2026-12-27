package com.ledgerline.reconciliation.persistence;

import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.reconciliation.domain.OtherCashMovement;
import com.ledgerline.reconciliation.domain.OverdueSubject;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * Reconciliation checks for the verifier, computed independently of the database's triggers and
 * read in the verifier's snapshot. Other modules are read only through their published views.
 */
@Repository
public class ReconciliationConsistencyQueries {

  private static final String BANK_KINDS = "('BANK_DEPOSIT', 'PAYOUT_CLEARED', 'BANK_FEE')";

  private final JdbcClient jdbc;

  ReconciliationConsistencyQueries(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /**
   * Settlement clearing accounts whose balance differs from the nets of the closed settlement
   * batches of their ledger and currency less the deposits matched to those batches.
   */
  public List<ConsistencyIssue> clearingEquation(LedgerId ledgerId, int limit) {
    return jdbc
        .sql(
            "SELECT a.account_id, a.currency, a.posted_minor,"
                + " coalesce((SELECT sum(b.net_minor) FROM ledger.settlement_batches_view b"
                + "  WHERE b.ledger_id = a.ledger_id AND b.currency = a.currency"
                + "    AND b.status = 'CLOSED'), 0) AS closed_nets,"
                + " coalesce((SELECT sum(l.amount_minor) FROM ledger.bank_statement_lines l"
                + "  JOIN ledger.inbound_files f ON f.id = l.file_id"
                + "  WHERE f.ledger_id = a.ledger_id AND f.currency = a.currency"
                + "    AND l.classification = 'DEPOSIT_MATCHED'), 0) AS deposits"
                + " FROM ledger.account_balances_view a"
                + " WHERE a.ledger_id = :ledger AND a.system_role = 'SETTLEMENT_CLEARING'"
                + " ORDER BY a.account_id LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) -> {
          long expected = rs.getLong("closed_nets") - rs.getLong("deposits");
          return rs.getLong("posted_minor") == expected
              ? null
              : new ConsistencyIssue(
                  "CLEARING_DIFFERS_FROM_UNDEPOSITED_BATCHES",
                  Map.of(
                      "accountId", rs.getString("account_id"),
                      "currency", rs.getString("currency"),
                      "balance", Long.toString(rs.getLong("posted_minor")),
                      "closedNets", Long.toString(rs.getLong("closed_nets")),
                      "matchedDeposits", Long.toString(rs.getLong("deposits"))));
        })
        .list()
        .stream()
        .filter(Objects::nonNull)
        .toList();
  }

  /**
   * Bank cash accounts whose movements from bank reconciliation transactions differ from the
   * matched statement lines of their ledger and currency.
   */
  public List<ConsistencyIssue> bankCashMovements(LedgerId ledgerId, int limit) {
    return jdbc
        .sql(
            "SELECT a.account_id, a.currency,"
                + " coalesce((SELECT sum(CASE e.direction WHEN 'DEBIT' THEN e.amount_minor"
                + "                    ELSE -e.amount_minor END)"
                + "  FROM ledger.transaction_entries_view e"
                + "  WHERE e.account_id = a.account_id AND e.entry_status = 'POSTED'"
                + "    AND e.kind IN "
                + BANK_KINDS
                + "), 0) AS bank_moves,"
                + " coalesce((SELECT sum(l.amount_minor) FROM ledger.bank_statement_lines l"
                + "  JOIN ledger.inbound_files f ON f.id = l.file_id"
                + "  WHERE f.ledger_id = a.ledger_id AND f.currency = a.currency"
                + "    AND l.transaction_id IS NOT NULL), 0) AS matched_lines"
                + " FROM ledger.account_balances_view a"
                + " WHERE a.ledger_id = :ledger AND a.system_role = 'BANK_CASH'"
                + " ORDER BY a.account_id LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            rs.getLong("bank_moves") == rs.getLong("matched_lines")
                ? null
                : new ConsistencyIssue(
                    "BANK_CASH_DIFFERS_FROM_MATCHED_LINES",
                    Map.of(
                        "accountId", rs.getString("account_id"),
                        "currency", rs.getString("currency"),
                        "reconciliationMovements", Long.toString(rs.getLong("bank_moves")),
                        "matchedLines", Long.toString(rs.getLong("matched_lines")))))
        .list()
        .stream()
        .filter(Objects::nonNull)
        .toList();
  }

  /**
   * Bank reconciliation transactions of the ledger that belong to no statement line, or whose
   * line's amount differs from the bank cash they moved.
   */
  public List<ConsistencyIssue> bankTransactions(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "WITH txns AS ("
                + "  SELECT e.transaction_id, e.kind,"
                + "    sum(CASE WHEN a.system_role = 'BANK_CASH' THEN"
                + "        CASE e.direction WHEN 'DEBIT' THEN e.amount_minor ELSE -e.amount_minor END"
                + "        ELSE 0 END) AS cash"
                + "  FROM ledger.transaction_entries_view e"
                + "  JOIN ledger.account_balances_view a ON a.account_id = e.account_id"
                + "  WHERE e.ledger_id = :ledger AND e.kind IN "
                + BANK_KINDS
                + "    AND e.entry_status = 'POSTED'"
                + "  GROUP BY e.transaction_id, e.kind),"
                + " checked AS ("
                + "  SELECT t.transaction_id, t.kind, t.cash,"
                + "   (SELECT count(*) FROM ledger.bank_statement_lines l"
                + "    WHERE l.transaction_id = t.transaction_id) AS lines,"
                + "   (SELECT max(l.amount_minor) FROM ledger.bank_statement_lines l"
                + "    WHERE l.transaction_id = t.transaction_id) AS amount"
                + "  FROM txns t)"
                + " SELECT * FROM checked WHERE lines <> 1 OR amount <> cash"
                + " ORDER BY transaction_id LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            new ConsistencyIssue(
                rs.getLong("lines") == 1
                    ? "BANK_TRANSACTION_DIFFERS_FROM_LINE"
                    : "BANK_TRANSACTION_NOT_ONE_LINE",
                Map.of(
                    "transactionId", rs.getString("transaction_id"),
                    "kind", rs.getString("kind"),
                    "lines", Long.toString(rs.getLong("lines")),
                    "cashMoved", Long.toString(rs.getLong("cash")))))
        .list();
  }

  /**
   * Matched deposit and payout-debit lines of the ledger whose recorded subjects are missing, of
   * the other kind, do not sum to the line, or are not a closed batch's net or a paid payout's
   * amount in the line's ledger and currency.
   */
  public List<ConsistencyIssue> lineSubjects(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT l.id, l.classification, l.amount_minor,"
                + " count(s.subject_id) AS subjects, coalesce(sum(s.amount_minor), 0) AS total,"
                + " count(*) FILTER (WHERE s.subject_id IS NOT NULL AND (s.subject_type"
                + "   <> CASE l.classification WHEN 'DEPOSIT_MATCHED' THEN 'SETTLEMENT_BATCH'"
                + "      ELSE 'PAYOUT' END"
                + "   OR (s.subject_type = 'SETTLEMENT_BATCH' AND NOT EXISTS ("
                + "     SELECT 1 FROM ledger.settlement_batches_view b WHERE b.id = s.subject_id"
                + "     AND b.status = 'CLOSED' AND b.ledger_id = f.ledger_id"
                + "     AND b.currency = f.currency AND b.net_minor = s.amount_minor))"
                + "   OR (s.subject_type = 'PAYOUT' AND NOT EXISTS ("
                + "     SELECT 1 FROM ledger.payouts_view p WHERE p.id = s.subject_id"
                + "     AND p.status IN ('PAID', 'RETURNED') AND p.ledger_id = f.ledger_id"
                + "     AND p.currency = f.currency AND p.amount_minor = -s.amount_minor))))"
                + "   AS invalid"
                + " FROM ledger.bank_statement_lines l"
                + " JOIN ledger.inbound_files f ON f.id = l.file_id"
                + " LEFT JOIN ledger.bank_statement_line_subjects s ON s.line_id = l.id"
                + " WHERE f.ledger_id = :ledger"
                + " AND (l.classification IN ('DEPOSIT_MATCHED', 'PAYOUT_MATCHED')"
                + "      OR s.subject_id IS NOT NULL)"
                + " GROUP BY l.id, l.classification, l.amount_minor"
                + " HAVING l.classification NOT IN ('DEPOSIT_MATCHED', 'PAYOUT_MATCHED')"
                + "     OR count(s.subject_id) = 0"
                + "     OR coalesce(sum(s.amount_minor), 0) <> l.amount_minor"
                + "     OR count(*) FILTER (WHERE s.subject_id IS NOT NULL AND (s.subject_type"
                + "   <> CASE l.classification WHEN 'DEPOSIT_MATCHED' THEN 'SETTLEMENT_BATCH'"
                + "      ELSE 'PAYOUT' END"
                + "   OR (s.subject_type = 'SETTLEMENT_BATCH' AND NOT EXISTS ("
                + "     SELECT 1 FROM ledger.settlement_batches_view b WHERE b.id = s.subject_id"
                + "     AND b.status = 'CLOSED' AND b.ledger_id = f.ledger_id"
                + "     AND b.currency = f.currency AND b.net_minor = s.amount_minor))"
                + "   OR (s.subject_type = 'PAYOUT' AND NOT EXISTS ("
                + "     SELECT 1 FROM ledger.payouts_view p WHERE p.id = s.subject_id"
                + "     AND p.status IN ('PAID', 'RETURNED') AND p.ledger_id = f.ledger_id"
                + "     AND p.currency = f.currency AND p.amount_minor = -s.amount_minor)))) > 0"
                + " ORDER BY l.id LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            new ConsistencyIssue(
                "LINE_SUBJECTS_INCONSISTENT",
                Map.of(
                    "lineId", rs.getString("id"),
                    "classification", String.valueOf(rs.getString("classification")),
                    "lineAmount", Long.toString(rs.getLong("amount_minor")),
                    "subjects", Long.toString(rs.getLong("subjects")),
                    "subjectTotal", Long.toString(rs.getLong("total")),
                    "invalidSubjects", Long.toString(rs.getLong("invalid")))))
        .list();
  }

  /**
   * Settlement items, batch deposits and payout clearances matched by more than one line of the
   * ledger's files.
   */
  /**
   * INV-50: breaks resolved WRITTEN_OFF (since the approval policy started) or MATCHED_MANUALLY
   * without the executed approval of the matching action that produced the resolution.
   */
  public List<ConsistencyIssue> approvalResolutions(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT b.id, b.resolution FROM ledger.reconciliation_breaks b"
                + " WHERE b.ledger_id = :ledgerId"
                + "   AND (b.resolution = 'MATCHED_MANUALLY' OR (b.resolution = 'WRITTEN_OFF'"
                + "     AND b.resolved_at >= (SELECT protected_from FROM ledger.approval_policy_view)))"
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.approval_requests_view r"
                + "     WHERE r.id = b.approval_request_id AND r.ledger_id = b.ledger_id"
                + "       AND r.break_id = b.id AND r.status = 'EXECUTED'"
                + "       AND ((b.resolution = 'WRITTEN_OFF' AND r.action = 'WRITE_OFF'"
                + "             AND r.executed_transaction_id = b.adjustment_transaction_id)"
                + "         OR (b.resolution = 'MATCHED_MANUALLY' AND r.action = 'MANUAL_MATCH'"
                + "             AND r.executed_match_id = b.line_id)))"
                + " ORDER BY b.opened_at, b.id LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) ->
            new ConsistencyIssue(
                "RESOLUTION_WITHOUT_EXECUTED_APPROVAL",
                Map.of("breakId", rs.getString("id"), "resolution", rs.getString("resolution"))))
        .list();
  }

  /** INV-52: AMBIGUOUS_MATCH breaks with no stored candidate. */
  public List<ConsistencyIssue> ambiguousWithoutCandidates(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT b.id FROM ledger.reconciliation_breaks b"
                + " WHERE b.ledger_id = :ledgerId AND b.kind = 'AMBIGUOUS_MATCH'"
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.reconciliation_match_candidates c"
                + "     WHERE c.break_id = b.id)"
                + " ORDER BY b.opened_at, b.id LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) ->
            new ConsistencyIssue("NO_STORED_CANDIDATE", Map.of("breakId", rs.getString("id"))))
        .list();
  }

  public List<ConsistencyIssue> multipleMatches(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT 'SETTLEMENT_ITEM' AS subject, l.matched_item_id AS id, count(*) AS n"
                + " FROM ledger.settlement_report_lines l JOIN ledger.inbound_files f"
                + " ON f.id = l.file_id WHERE f.ledger_id = :ledger"
                + " AND l.matched_item_id IS NOT NULL GROUP BY l.matched_item_id HAVING count(*) > 1"
                + " UNION ALL"
                + " SELECT 'SETTLEMENT_BATCH', l.matched_batch_id, count(*)"
                + " FROM ledger.bank_statement_lines l JOIN ledger.inbound_files f"
                + " ON f.id = l.file_id WHERE f.ledger_id = :ledger"
                + " AND l.matched_batch_id IS NOT NULL GROUP BY l.matched_batch_id HAVING count(*) > 1"
                + " UNION ALL"
                + " SELECT 'PAYOUT', l.matched_payout_id, count(*)"
                + " FROM ledger.bank_statement_lines l JOIN ledger.inbound_files f"
                + " ON f.id = l.file_id WHERE f.ledger_id = :ledger"
                + " AND l.matched_payout_id IS NOT NULL GROUP BY l.matched_payout_id"
                + " HAVING count(*) > 1"
                + " UNION"
                + " SELECT s.subject_type, s.subject_id, count(*)"
                + " FROM ledger.bank_statement_line_subjects s"
                + " JOIN ledger.bank_statement_lines l ON l.id = s.line_id"
                + " JOIN ledger.inbound_files f ON f.id = l.file_id WHERE f.ledger_id = :ledger"
                + " GROUP BY s.subject_type, s.subject_id HAVING count(*) > 1"
                + " ORDER BY 1, 2 LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            new ConsistencyIssue(
                "MATCHED_MORE_THAN_ONCE",
                Map.of(
                    "subjectType", rs.getString(1),
                    "subjectId", rs.getString(2),
                    "lines", Long.toString(rs.getLong(3)))))
        .list();
  }

  /**
   * Reconciled files of the ledger with an unclassified staged line, and rejected files with any
   * staged line.
   */
  public List<ConsistencyIssue> fileClassification(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "WITH staged AS ("
                + "  SELECT file_id, classification FROM ledger.settlement_report_lines"
                + "  UNION ALL SELECT file_id, classification FROM ledger.payout_status_lines"
                + "  UNION ALL SELECT file_id, classification FROM ledger.bank_statement_lines)"
                + " SELECT f.id, f.status, count(*) FILTER (WHERE s.classification IS NULL) AS open,"
                + " count(*) AS lines, f.line_count"
                + " FROM ledger.inbound_files f JOIN staged s ON s.file_id = f.id"
                + " WHERE f.ledger_id = :ledger AND f.status IN ('RECONCILED', 'REJECTED')"
                + " GROUP BY f.id, f.status, f.line_count"
                + " HAVING f.status = 'REJECTED' OR count(*) FILTER (WHERE s.classification IS NULL) > 0"
                + "     OR count(*) <> f.line_count"
                + " ORDER BY f.id LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            new ConsistencyIssue(
                "REJECTED".equals(rs.getString("status"))
                    ? "REJECTED_FILE_HAS_LINES"
                    : "RECONCILED_FILE_NOT_FULLY_CLASSIFIED",
                Map.of(
                    "fileId", rs.getString("id"),
                    "unclassified", Long.toString(rs.getLong("open")),
                    "lines", Long.toString(rs.getLong("lines")))))
        .list();
  }

  /** A review item about one subject. */

  /** Closed batches that moved money, closed before the cutoff, without a matched deposit. */
  public List<OverdueSubject> undepositedBatches(UUID ledgerId, Instant cutoff, int limit) {
    return jdbc.sql(
            "SELECT b.id, b.currency, b.closed_at FROM ledger.settlement_batches_view b"
                + " WHERE (CAST(:ledger AS uuid) IS NULL OR b.ledger_id = :ledger)"
                + " AND b.status = 'CLOSED' AND b.net_minor <> 0 AND b.closed_at < :cutoff"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.bank_statement_line_subjects s"
                + "                 WHERE s.subject_type = 'SETTLEMENT_BATCH'"
                + "                   AND s.subject_id = b.id)"
                + " ORDER BY b.closed_at, b.id LIMIT :limit")
        .param("ledger", ledgerId)
        .param("cutoff", Sql.ts(cutoff))
        .param("limit", limit)
        .query((rs, row) ->
            new OverdueSubject(
                "SETTLEMENT_BATCH",
                rs.getObject(1, UUID.class),
                rs.getString(2),
                Sql.instant(rs, "closed_at")))
        .list();
  }

  /** PAID payouts paid before the cutoff whose bank debit is not matched. */
  public List<OverdueSubject> unclearedPayouts(UUID ledgerId, Instant cutoff, int limit) {
    return jdbc.sql(
            "SELECT p.id, p.currency, p.paid_at FROM ledger.payouts_view p"
                + " WHERE (CAST(:ledger AS uuid) IS NULL OR p.ledger_id = :ledger)"
                + " AND p.status = 'PAID' AND p.paid_at < :cutoff"
                + " AND NOT EXISTS (SELECT 1 FROM ledger.bank_statement_line_subjects s"
                + "                 WHERE s.subject_type = 'PAYOUT'"
                + "                   AND s.subject_id = p.id)"
                + " ORDER BY p.paid_at, p.id LIMIT :limit")
        .param("ledger", ledgerId)
        .param("cutoff", Sql.ts(cutoff))
        .param("limit", limit)
        .query((rs, row) ->
            new OverdueSubject(
                "PAYOUT", rs.getObject(1, UUID.class), rs.getString(2), Sql.instant(rs, "paid_at")))
        .list();
  }

  /**
   * Bank cash moved by anything other than bank reconciliation transactions and adjustments: by
   * currency, the signed sum of such movements, debit-positive. Only bank cash under reconciliation
   * counts, that is a ledger and currency with at least one reconciled bank statement.
   */
  public List<OtherCashMovement> otherCashMovements(UUID ledgerId) {
    return jdbc.sql(
            "SELECT a.account_id, a.currency,"
                + " coalesce(sum(CASE e.direction WHEN 'DEBIT' THEN e.amount_minor"
                + "              ELSE -e.amount_minor END), 0) AS other"
                + " FROM ledger.account_balances_view a"
                + " JOIN ledger.transaction_entries_view e ON e.account_id = a.account_id"
                + "  AND e.entry_status = 'POSTED' AND e.kind NOT IN "
                + BANK_KINDS
                + "  AND e.kind <> 'ADJUSTMENT'"
                + " WHERE (CAST(:ledger AS uuid) IS NULL OR a.ledger_id = :ledger)"
                + " AND a.system_role = 'BANK_CASH'"
                + " AND EXISTS (SELECT 1 FROM ledger.inbound_files f WHERE f.ledger_id = a.ledger_id"
                + "  AND f.currency = a.currency AND f.kind = 'BANK_STATEMENT'"
                + "  AND f.status = 'RECONCILED')"
                + " GROUP BY a.account_id, a.currency"
                + " HAVING coalesce(sum(CASE e.direction WHEN 'DEBIT' THEN e.amount_minor"
                + "                     ELSE -e.amount_minor END), 0) <> 0"
                + " ORDER BY a.account_id")
        .param("ledger", ledgerId)
        .query((rs, row) ->
            new OtherCashMovement(rs.getObject(1, UUID.class), rs.getString(2), rs.getLong(3)))
        .list();
  }
}
