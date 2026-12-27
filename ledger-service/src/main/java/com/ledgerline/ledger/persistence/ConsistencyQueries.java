package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountState;
import com.ledgerline.ledger.domain.BalanceDifference;
import com.ledgerline.ledger.domain.BalanceSums;
import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.EntryTotals;
import com.ledgerline.ledger.domain.IdempotencyKeyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionIssue;
import com.ledgerline.shared.money.CurrencyCode;
import java.util.Collection;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * Raw reads for independent consistency checks. Each method is one statement; callers that compare
 * results of several methods must run them in one snapshot.
 */
@Repository
public class ConsistencyQueries {

  private final JdbcClient jdbc;

  ConsistencyQueries(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  public String isolationLevel() {
    return jdbc.sql(
            "SELECT current_setting('transaction_isolation') || CASE"
                + " current_setting('transaction_read_only') WHEN 'on' THEN ', read only'"
                + " ELSE '' END")
        .query(String.class)
        .single();
  }

  public List<AccountState> accountStates(LedgerId ledgerId) {
    return jdbc.sql(
            "SELECT b.account_id, b.normal_balance, b.allow_negative, a.currency,"
                + " b.posted_debits, b.posted_credits, b.pending_debits, b.pending_credits,"
                + " b.version"
                + " FROM ledger.account_balances b JOIN ledger.accounts a ON a.id = b.account_id"
                + " WHERE a.ledger_id = :ledgerId ORDER BY b.account_id")
        .param("ledgerId", ledgerId.value())
        .query((rs, n) ->
            new AccountState(
                AccountId.of(rs.getObject("account_id", UUID.class)),
                NormalBalance.valueOf(rs.getString("normal_balance")),
                rs.getBoolean("allow_negative"),
                CurrencyCode.of(rs.getString("currency")),
                new BalanceSums(
                    rs.getLong("posted_debits"),
                    rs.getLong("posted_credits"),
                    rs.getLong("pending_debits"),
                    rs.getLong("pending_credits")),
                rs.getLong("version")))
        .list();
  }

  public List<EntryTotals> entryTotals(LedgerId ledgerId) {
    return jdbc.sql(
            "SELECT account_id,"
                + " coalesce(sum(amount_minor) FILTER (WHERE status = 'POSTED'"
                + "   AND direction = 'DEBIT'), 0) AS posted_debits,"
                + " coalesce(sum(amount_minor) FILTER (WHERE status = 'POSTED'"
                + "   AND direction = 'CREDIT'), 0) AS posted_credits,"
                + " coalesce(sum(amount_minor) FILTER (WHERE status = 'PENDING'"
                + "   AND direction = 'DEBIT'), 0) AS pending_debits,"
                + " coalesce(sum(amount_minor) FILTER (WHERE status = 'PENDING'"
                + "   AND direction = 'CREDIT'), 0) AS pending_credits,"
                + " count(*) AS entry_count,"
                + " count(*) FILTER (WHERE status = 'DISCARDED') AS discarded_count,"
                + " max(account_version) AS max_version"
                + " FROM ledger.entries WHERE ledger_id = :ledgerId"
                + " GROUP BY account_id ORDER BY account_id")
        .param("ledgerId", ledgerId.value())
        .query((rs, n) ->
            new EntryTotals(
                AccountId.of(rs.getObject("account_id", UUID.class)),
                new BalanceSums(
                    rs.getLong("posted_debits"),
                    rs.getLong("posted_credits"),
                    rs.getLong("pending_debits"),
                    rs.getLong("pending_credits")),
                rs.getLong("entry_count"),
                rs.getLong("discarded_count"),
                rs.getLong("max_version")))
        .list();
  }

  /**
   * Accounts of a ledger, or of the given accounts only when {@code onlyAccounts} is not null,
   * whose balance row differs from the balance rebuilt from their entries: posted and pending-only
   * sums, and a version of one step per entry appended and per pending entry discarded. One
   * statement, so balance rows and entries are read from the same snapshot even at READ COMMITTED.
   */
  public List<BalanceDifference> balanceDifferences(
      LedgerId ledgerId, Collection<AccountId> onlyAccounts) {
    return jdbc.sql(
            "SELECT b.account_id, b.posted_debits, b.posted_credits, b.pending_debits,"
                + " b.pending_credits, b.version,"
                + " coalesce(e.posted_debits, 0) AS r_posted_debits,"
                + " coalesce(e.posted_credits, 0) AS r_posted_credits,"
                + " coalesce(e.pending_debits, 0) AS r_pending_debits,"
                + " coalesce(e.pending_credits, 0) AS r_pending_credits,"
                + " coalesce(e.steps, 0) AS r_version"
                + " FROM ledger.account_balances b"
                + " JOIN ledger.accounts a ON a.id = b.account_id"
                + " LEFT JOIN ("
                + "   SELECT account_id,"
                + "     sum(amount_minor) FILTER (WHERE status = 'POSTED' AND direction = 'DEBIT')"
                + "       AS posted_debits,"
                + "     sum(amount_minor) FILTER (WHERE status = 'POSTED' AND direction = 'CREDIT')"
                + "       AS posted_credits,"
                + "     sum(amount_minor) FILTER (WHERE status = 'PENDING' AND direction = 'DEBIT')"
                + "       AS pending_debits,"
                + "     sum(amount_minor) FILTER (WHERE status = 'PENDING' AND direction = 'CREDIT')"
                + "       AS pending_credits,"
                + "     count(*) + count(*) FILTER (WHERE status = 'DISCARDED') AS steps"
                + "   FROM ledger.entries WHERE ledger_id = :ledgerId GROUP BY account_id"
                + " ) e ON e.account_id = b.account_id"
                + " WHERE a.ledger_id = :ledgerId"
                + " AND (:allAccounts OR b.account_id = ANY (:accountIds))"
                + " AND (b.posted_debits <> coalesce(e.posted_debits, 0)"
                + "   OR b.posted_credits <> coalesce(e.posted_credits, 0)"
                + "   OR b.pending_debits <> coalesce(e.pending_debits, 0)"
                + "   OR b.pending_credits <> coalesce(e.pending_credits, 0)"
                + "   OR b.version <> coalesce(e.steps, 0))"
                + " ORDER BY b.account_id")
        .param("ledgerId", ledgerId.value())
        .param("allAccounts", onlyAccounts == null)
        .param(
            "accountIds",
            (onlyAccounts == null ? List.<AccountId>of() : onlyAccounts)
                .stream().map(AccountId::value).toArray(UUID[]::new))
        .query((rs, n) ->
            new BalanceDifference(
                AccountId.of(rs.getObject("account_id", UUID.class)),
                new BalanceSums(
                    rs.getLong("posted_debits"),
                    rs.getLong("posted_credits"),
                    rs.getLong("pending_debits"),
                    rs.getLong("pending_credits")),
                rs.getLong("version"),
                new BalanceSums(
                    rs.getLong("r_posted_debits"),
                    rs.getLong("r_posted_credits"),
                    rs.getLong("r_pending_debits"),
                    rs.getLong("r_pending_credits")),
                rs.getLong("r_version")))
        .list();
  }

  public long accountCount(LedgerId ledgerId) {
    return jdbc.sql("SELECT count(*) FROM ledger.accounts WHERE ledger_id = :ledgerId")
        .param("ledgerId", ledgerId.value())
        .query(Long.class)
        .single();
  }

  /** Debits minus credits per currency over entries of one status. */
  public Map<CurrencyCode, Long> netByCurrency(LedgerId ledgerId, String status) {
    Map<CurrencyCode, Long> result = new TreeMap<>();
    jdbc.sql(
            "SELECT currency,"
                + " sum(CASE direction WHEN 'DEBIT' THEN amount_minor ELSE -amount_minor END)"
                + " AS net"
                + " FROM ledger.entries WHERE ledger_id = :ledgerId AND status = :status"
                + " GROUP BY currency")
        .param("ledgerId", ledgerId.value())
        .param("status", status)
        .query(rs -> {
          result.put(CurrencyCode.of(rs.getString("currency")), rs.getLong("net"));
        });
    return result;
  }

  public long transactionCount(LedgerId ledgerId) {
    return jdbc.sql("SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = :ledgerId")
        .param("ledgerId", ledgerId.value())
        .query(Long.class)
        .single();
  }

  public List<TransactionIssue> transactionIssues(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "WITH per_txn AS ("
                + "   SELECT transaction_id, count(*) AS n,"
                + "     bool_or(direction = 'DEBIT') AS has_debit,"
                + "     bool_or(direction = 'CREDIT') AS has_credit"
                + "   FROM ledger.entries WHERE ledger_id = :ledgerId GROUP BY transaction_id),"
                + " unbalanced AS ("
                + "   SELECT DISTINCT transaction_id FROM ("
                + "     SELECT transaction_id, status, currency,"
                + "       sum(CASE direction WHEN 'DEBIT' THEN amount_minor ELSE -amount_minor END)"
                + "         AS net"
                + "     FROM ledger.entries"
                + "     WHERE ledger_id = :ledgerId AND status IN ('POSTED', 'PENDING')"
                + "     GROUP BY transaction_id, status, currency) g"
                + "   WHERE g.net <> 0)"
                + " SELECT t.id, CASE"
                + "   WHEN coalesce(p.n, 0) < 2 THEN 'FEWER_THAN_TWO_ENTRIES'"
                + "   WHEN NOT (p.has_debit AND p.has_credit) THEN 'MISSING_DEBIT_OR_CREDIT'"
                + "   ELSE 'UNBALANCED' END AS reason"
                + " FROM ledger.ledger_transactions t"
                + " LEFT JOIN per_txn p ON p.transaction_id = t.id"
                + " LEFT JOIN unbalanced u ON u.transaction_id = t.id"
                + " WHERE t.ledger_id = :ledgerId"
                + "   AND (coalesce(p.n, 0) < 2 OR NOT (p.has_debit AND p.has_credit)"
                + "     OR u.transaction_id IS NOT NULL)"
                + " ORDER BY t.booking_seq LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) ->
            new TransactionIssue(
                TransactionId.of(rs.getObject("id", UUID.class)), rs.getString("reason")))
        .list();
  }

  public List<IdempotencyKeyIssue> idempotencyKeyIssues(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT api_key_id, idempotency_key, reason FROM ("
                + " SELECT k.api_key_id, k.idempotency_key, k.created_at, CASE"
                + "   WHEN k.completed_at IS NULL THEN 'INCOMPLETE'"
                + "   WHEN k.operation = 'RELEASE_HOLD' THEN CASE"
                + "     WHEN h.id IS NULL THEN 'HOLD_MISSING'"
                + "     WHEN h.ledger_id <> k.ledger_id THEN 'LEDGER_MISMATCH'"
                + "     WHEN h.closed_by_api_key_id IS DISTINCT FROM k.api_key_id"
                + "       THEN 'PRINCIPAL_MISMATCH'"
                + "     END"
                + "   WHEN k.operation IN ('PROPOSE_APPROVAL', 'DECIDE_APPROVAL') THEN CASE"
                + "     WHEN a.id IS NULL THEN 'APPROVAL_MISSING'"
                + "     WHEN a.ledger_id <> k.ledger_id THEN 'LEDGER_MISMATCH'"
                + "     WHEN k.operation = 'PROPOSE_APPROVAL'"
                + "       AND a.requested_by_api_key_id <> k.api_key_id THEN 'PRINCIPAL_MISMATCH'"
                + "     WHEN k.operation = 'DECIDE_APPROVAL'"
                + "       AND a.decided_by_api_key_id IS DISTINCT FROM k.api_key_id"
                + "       THEN 'PRINCIPAL_MISMATCH'"
                + "     WHEN k.transaction_id IS NOT NULL AND t.id IS NULL"
                + "       THEN 'TRANSACTION_MISSING'"
                + "     WHEN k.transaction_id IS NOT NULL"
                + "       AND t.created_by_api_key_id <> k.api_key_id THEN 'PRINCIPAL_MISMATCH'"
                + "     END"
                + "   WHEN t.id IS NULL THEN 'TRANSACTION_MISSING'"
                + "   WHEN t.ledger_id <> k.ledger_id THEN 'LEDGER_MISMATCH'"
                + "   WHEN t.created_by_api_key_id <> k.api_key_id THEN 'PRINCIPAL_MISMATCH'"
                + "   END AS reason"
                + " FROM ledger.idempotency_keys k"
                + " LEFT JOIN ledger.ledger_transactions t ON t.id = k.transaction_id"
                + " LEFT JOIN ledger.holds h ON k.resource_type = 'HOLD' AND h.id = k.resource_id"
                + " LEFT JOIN ledger.approval_requests_view a"
                + "   ON k.resource_type = 'APPROVAL_REQUEST' AND a.id = k.resource_id"
                + " WHERE k.ledger_id = :ledgerId) checked"
                + " WHERE reason IS NOT NULL"
                + " ORDER BY created_at LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) ->
            new IdempotencyKeyIssue(
                PrincipalId.of(rs.getObject("api_key_id", UUID.class)),
                rs.getString("idempotency_key"),
                rs.getString("reason")))
        .list();
  }

  public List<TransactionId> unattributedPostedTransactions(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT id FROM ledger.ledger_transactions"
                + " WHERE ledger_id = :ledgerId AND status = 'POSTED'"
                + " AND created_by_api_key_id IS NULL"
                + " ORDER BY booking_seq LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) -> TransactionId.of(rs.getObject("id", UUID.class)))
        .list();
  }

  /** Lowers the statement timeout for the rest of the current transaction only. */
  public void setStatementTimeout(java.time.Duration timeout) {
    long millis = Math.max(1, timeout.toMillis());
    jdbc.sql("SET LOCAL statement_timeout = '" + millis + "ms'").update();
  }

  /**
   * INV-07: holds whose state disagrees with their authorization or capture transaction, or whose
   * captured amount exceeds the authorized amount.
   */
  public List<ConsistencyIssue> holdIssues(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT id, reason FROM ("
                + " SELECT h.id, CASE"
                + "   WHEN h.captured_amount_minor > h.authorized_amount_minor"
                + "     THEN 'CAPTURED_EXCEEDS_AUTHORIZED'"
                + "   WHEN a.kind <> 'HOLD_AUTHORIZATION' OR a.status <> CASE h.state"
                + "     WHEN 'AUTHORIZED' THEN 'PENDING' ELSE 'ARCHIVED' END"
                + "     THEN 'AUTHORIZATION_STATUS_MISMATCH'"
                + "   WHEN ae.n <> 2 OR ae.matching <> 2 THEN 'AUTHORIZATION_ENTRIES_MISMATCH'"
                + "   WHEN h.state = 'CAPTURED' AND (c.kind IS DISTINCT FROM 'HOLD_CAPTURE'"
                + "     OR c.status IS DISTINCT FROM 'POSTED') THEN 'CAPTURE_STATUS_MISMATCH'"
                + "   WHEN h.state = 'CAPTURED' AND (ce.n <> 2 OR ce.matching <> 2)"
                + "     THEN 'CAPTURE_AMOUNT_MISMATCH'"
                + "   WHEN h.state <> 'CAPTURED' AND h.capture_transaction_id IS NOT NULL"
                + "     THEN 'CAPTURE_WITHOUT_CAPTURED_STATE'"
                + "   END AS reason"
                + " FROM ledger.holds h"
                + " JOIN ledger.ledger_transactions a ON a.id = h.authorization_transaction_id"
                + " LEFT JOIN ledger.ledger_transactions c ON c.id = h.capture_transaction_id"
                + " CROSS JOIN LATERAL ("
                + "   SELECT count(*) AS n, count(*) FILTER (WHERE e.currency = h.currency"
                + "     AND e.amount_minor = h.authorized_amount_minor"
                + "     AND e.status = CASE h.state WHEN 'AUTHORIZED' THEN 'PENDING'"
                + "       ELSE 'DISCARDED' END"
                + "     AND ((e.account_id = h.source_account_id AND e.direction = 'DEBIT')"
                + "       OR (e.account_id = h.destination_account_id AND e.direction = 'CREDIT')))"
                + "     AS matching"
                + "   FROM ledger.entries e WHERE e.transaction_id = a.id) ae"
                + " LEFT JOIN LATERAL ("
                + "   SELECT count(*) AS n, count(*) FILTER (WHERE e.currency = h.currency"
                + "     AND e.amount_minor = h.captured_amount_minor AND e.status = 'POSTED'"
                + "     AND ((e.account_id = h.source_account_id AND e.direction = 'DEBIT')"
                + "       OR (e.account_id = h.destination_account_id AND e.direction = 'CREDIT')))"
                + "     AS matching"
                + "   FROM ledger.entries e WHERE e.transaction_id = c.id) ce ON true"
                + " WHERE h.ledger_id = :ledgerId) checked"
                + " WHERE reason IS NOT NULL ORDER BY id LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) ->
            new ConsistencyIssue(rs.getString("reason"), Map.of("holdId", rs.getString("id"))))
        .list();
  }

  /**
   * INV-08: reversals that do not mirror their target's posted entries, that reverse a reversal or
   * a transaction that is not posted, or whose target is reversed more than once.
   */
  public List<ConsistencyIssue> reversalIssues(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT id, target, reason FROM ("
                + " SELECT r.id, t.id AS target, CASE"
                + "   WHEN t.kind = 'REVERSAL' THEN 'REVERSAL_OF_REVERSAL'"
                + "   WHEN t.status <> 'POSTED' THEN 'TARGET_NOT_POSTED'"
                + "   WHEN (SELECT count(*) FROM ledger.ledger_transactions r2"
                + "     WHERE r2.reverses_transaction_id = t.id) > 1 THEN 'REVERSED_MORE_THAN_ONCE'"
                + "   WHEN EXISTS ("
                + "     (SELECT account_id, currency,"
                + "        CASE direction WHEN 'DEBIT' THEN 'CREDIT' ELSE 'DEBIT' END, amount_minor,"
                + "        'POSTED'::text"
                + "      FROM ledger.entries WHERE transaction_id = t.id AND status = 'POSTED'"
                + "      EXCEPT ALL"
                + "      SELECT account_id, currency, direction, amount_minor, status"
                + "      FROM ledger.entries WHERE transaction_id = r.id)"
                + "     UNION ALL"
                + "     (SELECT account_id, currency, direction, amount_minor, status"
                + "      FROM ledger.entries WHERE transaction_id = r.id"
                + "      EXCEPT ALL"
                + "      SELECT account_id, currency,"
                + "        CASE direction WHEN 'DEBIT' THEN 'CREDIT' ELSE 'DEBIT' END, amount_minor,"
                + "        'POSTED'::text"
                + "      FROM ledger.entries WHERE transaction_id = t.id AND status = 'POSTED'))"
                + "     THEN 'MIRROR_MISMATCH'"
                + "   END AS reason"
                + " FROM ledger.ledger_transactions r"
                + " JOIN ledger.ledger_transactions t ON t.id = r.reverses_transaction_id"
                + " WHERE r.ledger_id = :ledgerId AND r.kind = 'REVERSAL') checked"
                + " WHERE reason IS NOT NULL ORDER BY id LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) ->
            new ConsistencyIssue(
                rs.getString("reason"),
                Map.of(
                    "transactionId", rs.getString("id"),
                    "reversesTransactionId", rs.getString("target"))))
        .list();
  }

  /**
   * INV-12: posted transactions effective inside a closed period that were created after the period
   * closed. Closing records its time after it holds the period lock, so every posting that
   * legitimately entered the period has an earlier created_at.
   */
  public List<ConsistencyIssue> closedPeriodIssues(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT t.id, p.id AS period_id"
                + " FROM ledger.ledger_transactions t"
                + " JOIN ledger.accounting_periods p ON p.ledger_id = t.ledger_id"
                + "   AND p.status = 'CLOSED'"
                + "   AND t.effective_at >= p.starts_at AND t.effective_at < p.ends_at"
                + " WHERE t.ledger_id = :ledgerId AND t.status = 'POSTED'"
                + "   AND t.created_at > p.closed_at"
                + " ORDER BY t.booking_seq LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) ->
            new ConsistencyIssue(
                "POSTED_INTO_CLOSED_PERIOD",
                Map.of(
                    "transactionId", rs.getString("id"),
                    "periodId", rs.getString("period_id"))))
        .list();
  }

  /**
   * INV-49: posted adjustments without an executed ADJUSTMENT or WRITE_OFF approval naming them
   * that carry an approval id, touch a protected account (bank cash, settlement clearing, payouts
   * in transit, a merchant payable) and were recorded since protection started, or were recorded
   * since every adjustment came under approval with a per-currency debit total above the ledger's
   * threshold then in effect.
   */
  public List<ConsistencyIssue> protectedAdjustmentIssues(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT t.id, t.approval_request_id FROM ledger.ledger_transactions t"
                + " WHERE t.ledger_id = :ledgerId AND t.kind = 'ADJUSTMENT' AND t.status = 'POSTED'"
                + "   AND (t.approval_request_id IS NOT NULL"
                + "     OR (t.created_at >= (SELECT protected_from FROM ledger.approval_policy_view)"
                + "       AND EXISTS (SELECT 1 FROM ledger.entries e"
                + "         JOIN ledger.accounts a ON a.id = e.account_id"
                + "         WHERE e.transaction_id = t.id"
                + "           AND (a.system_role IN"
                + "                  ('BANK_CASH', 'SETTLEMENT_CLEARING', 'PAYOUTS_IN_TRANSIT')"
                + "                OR EXISTS (SELECT 1 FROM ledger.merchants_view m"
                + "                           WHERE m.payable_account_id = a.id))))"
                + "     OR (t.created_at >= (SELECT all_adjustments_from"
                + "                          FROM ledger.approval_policy_view)"
                + "       AND EXISTS (SELECT 1 FROM ledger.entries e"
                + "         WHERE e.transaction_id = t.id AND e.direction = 'DEBIT'"
                + "         GROUP BY e.currency"
                + "         HAVING sum(e.amount_minor) > ledger.adjustment_threshold_at("
                + "           t.ledger_id, e.currency, t.created_at))))"
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.approval_requests_view r"
                + "     WHERE r.executed_transaction_id = t.id AND r.ledger_id = t.ledger_id"
                + "       AND r.status = 'EXECUTED' AND r.action IN ('ADJUSTMENT', 'WRITE_OFF')"
                + "       AND r.id IS NOT DISTINCT FROM"
                + "         coalesce(t.approval_request_id, r.id))"
                + " ORDER BY t.booking_seq LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) -> {
          String approval = rs.getString("approval_request_id");
          return new ConsistencyIssue(
              approval == null ? "NO_EXECUTED_APPROVAL" : "APPROVAL_NOT_EXECUTED",
              approval == null
                  ? Map.of("transactionId", rs.getString("id"))
                  : Map.of("transactionId", rs.getString("id"), "approvalRequestId", approval));
        })
        .list();
  }

  /**
   * Closed periods whose stored closing balances differ from the posted entry sums before the
   * period end. An account without a closing row is expected to have no such entries (it was opened
   * after the close).
   */
  public List<ConsistencyIssue> closingBalanceIssues(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT p.id AS period_id, a.id AS account_id,"
                + " coalesce(b.posted_debits, 0) AS stored_debits,"
                + " coalesce(b.posted_credits, 0) AS stored_credits,"
                + " s.debits, s.credits"
                + " FROM ledger.accounting_periods p"
                + " JOIN ledger.accounts a ON a.ledger_id = p.ledger_id"
                + " LEFT JOIN ledger.period_closing_balances b"
                + "   ON b.period_id = p.id AND b.account_id = a.id"
                + " CROSS JOIN LATERAL ("
                + "   SELECT coalesce(sum(e.amount_minor) FILTER (WHERE e.direction = 'DEBIT'), 0)"
                + "       AS debits,"
                + "     coalesce(sum(e.amount_minor) FILTER (WHERE e.direction = 'CREDIT'), 0)"
                + "       AS credits"
                + "   FROM ledger.entries e"
                + "   WHERE e.account_id = a.id AND e.status = 'POSTED'"
                + "     AND e.effective_at < p.ends_at) s"
                + " WHERE p.ledger_id = :ledgerId AND p.status = 'CLOSED'"
                + "   AND (coalesce(b.posted_debits, 0) <> s.debits"
                + "     OR coalesce(b.posted_credits, 0) <> s.credits)"
                + " ORDER BY p.starts_at, a.id LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) ->
            new ConsistencyIssue(
                "CLOSING_BALANCE_MISMATCH",
                Map.of(
                    "periodId",
                    rs.getString("period_id"),
                    "accountId",
                    rs.getString("account_id"),
                    "stored",
                    "PD=" + rs.getLong("stored_debits") + " PC=" + rs.getLong("stored_credits"),
                    "fromEntries",
                    "PD=" + rs.getLong("debits") + " PC=" + rs.getLong("credits"))))
        .list();
  }

  /**
   * INV-13: FX_CONVERSION transactions and their conversion records, checked independently of the
   * database trigger: one record per conversion transaction and none for other kinds, an FX
   * position account for both currencies, four posted legs matching the record, the exact unrounded
   * product, the residual, and HALF_EVEN rounding (ties computed as twice the rounded half).
   */
  public List<ConsistencyIssue> fxConversionIssues(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT transaction_id, conversion_id, reason FROM ("
                + " SELECT t.id AS transaction_id, c.id AS conversion_id, CASE"
                + "   WHEN t.kind <> 'FX_CONVERSION' THEN 'RECORD_FOR_OTHER_KIND'"
                + "   WHEN c.id IS NULL THEN 'RECORD_MISSING'"
                + "   WHEN NOT EXISTS (SELECT 1 FROM ledger.accounts a WHERE a.ledger_id = c.ledger_id"
                + "       AND a.currency = c.source_currency AND a.system_role = 'FX_POSITION')"
                + "     OR NOT EXISTS (SELECT 1 FROM ledger.accounts a WHERE a.ledger_id = c.ledger_id"
                + "       AND a.currency = c.target_currency AND a.system_role = 'FX_POSITION')"
                + "     THEN 'POSITION_ACCOUNT_MISSING'"
                + "   WHEN t.status <> 'POSTED' OR legs.total <> 4 OR legs.source_debit <> 1"
                + "     OR legs.source_position <> 1 OR legs.target_position <> 1"
                + "     OR legs.target_credit <> 1 THEN 'LEGS_MISMATCH'"
                + "   WHEN c.unrounded_target_minor <> c.source_amount_minor * c.rate"
                + "     * power(10::numeric, tc.minor_unit_exponent - sc.minor_unit_exponent)"
                + "     THEN 'UNROUNDED_MISMATCH'"
                + "   WHEN c.target_amount_minor + c.residual_minor <> c.unrounded_target_minor"
                + "     OR abs(c.residual_minor) > 0.5 THEN 'RESIDUAL_MISMATCH'"
                + "   WHEN c.target_amount_minor <> CASE"
                + "     WHEN c.unrounded_target_minor - floor(c.unrounded_target_minor) = 0.5"
                + "       THEN 2 * round(c.unrounded_target_minor / 2)"
                + "     ELSE round(c.unrounded_target_minor) END THEN 'NOT_HALF_EVEN'"
                + "   END AS reason"
                + " FROM ledger.ledger_transactions t"
                + " LEFT JOIN ledger.fx_conversions c ON c.transaction_id = t.id"
                + " LEFT JOIN ledger.currencies sc ON sc.code = c.source_currency"
                + " LEFT JOIN ledger.currencies tc ON tc.code = c.target_currency"
                + " LEFT JOIN LATERAL ("
                + "   SELECT count(*) AS total,"
                + "     count(*) FILTER (WHERE e.status = 'POSTED'"
                + "       AND e.account_id = c.source_account_id AND e.direction = 'DEBIT'"
                + "       AND e.amount_minor = c.source_amount_minor) AS source_debit,"
                + "     count(*) FILTER (WHERE e.status = 'POSTED' AND a.system_role = 'FX_POSITION'"
                + "       AND e.currency = c.source_currency AND e.direction = 'CREDIT'"
                + "       AND e.amount_minor = c.source_amount_minor) AS source_position,"
                + "     count(*) FILTER (WHERE e.status = 'POSTED' AND a.system_role = 'FX_POSITION'"
                + "       AND e.currency = c.target_currency AND e.direction = 'DEBIT'"
                + "       AND e.amount_minor = c.target_amount_minor) AS target_position,"
                + "     count(*) FILTER (WHERE e.status = 'POSTED'"
                + "       AND e.account_id = c.target_account_id AND e.direction = 'CREDIT'"
                + "       AND e.amount_minor = c.target_amount_minor) AS target_credit"
                + "   FROM ledger.entries e JOIN ledger.accounts a ON a.id = e.account_id"
                + "   WHERE e.transaction_id = t.id) legs ON true"
                + " WHERE t.ledger_id = :ledgerId"
                + "   AND (t.kind = 'FX_CONVERSION' OR c.id IS NOT NULL)) checked"
                + " WHERE reason IS NOT NULL ORDER BY transaction_id LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) -> {
          Map<String, String> subject = new java.util.TreeMap<>();
          subject.put("transactionId", rs.getString("transaction_id"));
          if (rs.getString("conversion_id") != null) {
            subject.put("conversionId", rs.getString("conversion_id"));
          }
          return new ConsistencyIssue(rs.getString("reason"), subject);
        })
        .list();
  }
}
