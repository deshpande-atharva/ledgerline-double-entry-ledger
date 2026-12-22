package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountState;
import com.ledgerline.ledger.domain.BalanceSums;
import com.ledgerline.ledger.domain.EntryTotals;
import com.ledgerline.ledger.domain.IdempotencyKeyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionIssue;
import com.ledgerline.shared.money.CurrencyCode;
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
                + " count(*) AS entry_count, max(account_version) AS max_version"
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
                rs.getLong("max_version")))
        .list();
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
            "SELECT k.api_key_id, k.idempotency_key, CASE"
                + "   WHEN k.completed_at IS NULL THEN 'INCOMPLETE'"
                + "   WHEN t.id IS NULL THEN 'TRANSACTION_MISSING'"
                + "   WHEN t.ledger_id <> k.ledger_id THEN 'LEDGER_MISMATCH'"
                + "   ELSE 'PRINCIPAL_MISMATCH' END AS reason"
                + " FROM ledger.idempotency_keys k"
                + " LEFT JOIN ledger.ledger_transactions t ON t.id = k.transaction_id"
                + " WHERE k.ledger_id = :ledgerId"
                + "   AND (k.completed_at IS NULL OR t.id IS NULL OR t.ledger_id <> k.ledger_id"
                + "     OR t.created_by_api_key_id <> k.api_key_id)"
                + " ORDER BY k.created_at LIMIT :limit")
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
}
