package com.ledgerline.payouts.persistence;

import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import java.util.List;
import java.util.Map;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * Payout checks for the verifier, computed from the payout tables and the published views of the
 * ledger and payments modules, independently of the triggers that enforce the same rules. They run
 * in the verifier's snapshot transaction.
 */
@Repository
public class PayoutConsistencyQueries {

  private static final String LIVE = "('CREATED', 'SUBMITTED', 'PAID')";

  private final JdbcClient jdbc;

  PayoutConsistencyQueries(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** Source transactions in more than one active payout item. */
  public List<ConsistencyIssue> duplicateActiveItems(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT i.source_transaction_id, count(*) AS items FROM ledger.payout_items i"
                + " JOIN ledger.payouts p ON p.id = i.payout_id"
                + " WHERE p.ledger_id = :ledger AND i.active"
                + " GROUP BY i.source_transaction_id HAVING count(*) > 1"
                + " ORDER BY i.source_transaction_id LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            new ConsistencyIssue(
                "SOURCE_IN_" + rs.getLong("items") + "_ACTIVE_PAYOUTS",
                Map.of("transactionId", rs.getString("source_transaction_id"))))
        .list();
  }

  /**
   * Payouts whose amount or item count differ from their items, whose items are active when they
   * should not be or the reverse, or whose amount is not positive.
   */
  public List<ConsistencyIssue> payoutTotals(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT p.id, p.status, p.amount_minor, p.item_count,"
                + " coalesce(sum(i.merchant_amount_minor), 0) AS total, count(i.id) AS n,"
                + " count(i.id) FILTER (WHERE i.active) AS active_n"
                + " FROM ledger.payouts p LEFT JOIN ledger.payout_items i ON i.payout_id = p.id"
                + " WHERE p.ledger_id = :ledger GROUP BY p.id"
                + " HAVING p.amount_minor <= 0"
                + "     OR p.amount_minor <> coalesce(sum(i.merchant_amount_minor), 0)"
                + "     OR p.item_count <> count(i.id)"
                + "     OR (p.status IN ('CANCELED', 'RETURNED')"
                + "         AND count(i.id) FILTER (WHERE i.active) <> 0)"
                + "     OR (p.status IN "
                + LIVE
                + " AND count(i.id) FILTER (WHERE i.active) <> count(i.id))"
                + " ORDER BY p.id LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            new ConsistencyIssue(
                "PAYOUT_DIFFERS_FROM_ITEMS",
                Map.of(
                    "payoutId",
                    rs.getString("id"),
                    "status",
                    rs.getString("status"),
                    "payout",
                    rs.getLong("amount_minor") + "/" + rs.getInt("item_count"),
                    "items",
                    rs.getLong("total")
                        + "/"
                        + rs.getLong("n")
                        + "/"
                        + rs.getLong("active_n")
                        + " active")))
        .list();
  }

  /**
   * Payouts whose PAYOUT transaction does not debit the merchant payable and credit payouts in
   * transit by the amount, whose reversal is missing, present when it should not be, or not the
   * mirror; and PAYOUT or PAYOUT_REVERSAL transactions that belong to no payout.
   */
  public List<ConsistencyIssue> payoutPostings(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "WITH expected AS ("
                + "  SELECT p.id AS payout_id, p.payout_transaction_id AS txn, 'PAYOUT' AS kind,"
                + "         m.payable_account_id AS debit, t.account_id AS credit, p.amount_minor"
                + "  FROM ledger.payouts p"
                + "  JOIN ledger.merchants_view m ON m.merchant_id = p.merchant_id"
                + "  JOIN ledger.account_balances_view t ON t.ledger_id = p.ledger_id"
                + "   AND t.currency = p.currency AND t.system_role = 'PAYOUTS_IN_TRANSIT'"
                + "  WHERE p.ledger_id = :ledger"
                + "  UNION ALL"
                + "  SELECT p.id, p.reversal_transaction_id, 'PAYOUT_REVERSAL', t.account_id,"
                + "         m.payable_account_id, p.amount_minor"
                + "  FROM ledger.payouts p"
                + "  JOIN ledger.merchants_view m ON m.merchant_id = p.merchant_id"
                + "  JOIN ledger.account_balances_view t ON t.ledger_id = p.ledger_id"
                + "   AND t.currency = p.currency AND t.system_role = 'PAYOUTS_IN_TRANSIT'"
                + "  WHERE p.ledger_id = :ledger AND p.reversal_transaction_id IS NOT NULL),"
                + " actual AS ("
                + "  SELECT e.transaction_id, e.kind, e.transaction_status,"
                + "         count(*) AS n,"
                + "         count(*) FILTER (WHERE e.entry_status = 'POSTED') AS posted,"
                + "         min(e.account_id::text) FILTER (WHERE e.direction = 'DEBIT') AS debit,"
                + "         min(e.account_id::text) FILTER (WHERE e.direction = 'CREDIT') AS credit,"
                + "         sum(e.amount_minor) FILTER (WHERE e.direction = 'DEBIT') AS debits,"
                + "         sum(e.amount_minor) FILTER (WHERE e.direction = 'CREDIT') AS credits"
                + "  FROM ledger.transaction_entries_view e"
                + "  WHERE e.ledger_id = :ledger AND e.kind IN ('PAYOUT', 'PAYOUT_REVERSAL')"
                + "  GROUP BY e.transaction_id, e.kind, e.transaction_status)"
                + " SELECT x.payout_id::text AS subject, 'payoutId' AS subject_kind,"
                + "        'POSTING_DIFFERS_FROM_PAYOUT' AS reason"
                + " FROM expected x LEFT JOIN actual a ON a.transaction_id = x.txn"
                + " WHERE a.transaction_id IS NULL OR a.kind <> x.kind"
                + "    OR a.transaction_status <> 'POSTED' OR a.n <> 2 OR a.posted <> 2"
                + "    OR a.debit <> x.debit::text OR a.credit <> x.credit::text"
                + "    OR a.debits <> x.amount_minor OR a.credits <> x.amount_minor"
                + " UNION ALL"
                + " SELECT p.id::text, 'payoutId', 'REVERSAL_DOES_NOT_MATCH_STATUS'"
                + " FROM ledger.payouts p WHERE p.ledger_id = :ledger"
                + "   AND (p.reversal_transaction_id IS NOT NULL)"
                + "       <> (p.status IN ('CANCELED', 'RETURNED'))"
                + " UNION ALL"
                + " SELECT a.transaction_id::text, 'transactionId', 'TRANSACTION_WITHOUT_PAYOUT'"
                + " FROM actual a WHERE NOT EXISTS (SELECT 1 FROM expected x"
                + "                                 WHERE x.txn = a.transaction_id)"
                + " ORDER BY 1 LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            new ConsistencyIssue(
                rs.getString("reason"),
                Map.of(rs.getString("subject_kind"), rs.getString("subject"))))
        .list();
  }

  /**
   * Merchants whose payable balance differs from what its movements explain: the payment movements
   * (captures, wallet fees and refunds), plus every other posted movement of the payable that is
   * neither a payment movement nor a payout (reversals, adjustments, transfers), less the amounts
   * of the merchant's CREATED, SUBMITTED and PAID payouts.
   */
  public List<ConsistencyIssue> merchantEquation(LedgerId ledgerId, int limit) {
    return jdbc
        .sql(
            "WITH payable AS ("
                + "  SELECT e.account_id, e.transaction_id, e.kind,"
                + "         sum(CASE e.direction WHEN 'CREDIT' THEN e.amount_minor"
                + "             ELSE -e.amount_minor END) AS amount"
                + "  FROM ledger.transaction_entries_view e"
                + "  JOIN ledger.merchants_view m ON m.payable_account_id = e.account_id"
                + "  WHERE m.ledger_id = :ledger AND e.entry_status = 'POSTED'"
                + "  GROUP BY e.account_id, e.transaction_id, e.kind)"
                + " SELECT m.merchant_id, b.posted_minor,"
                + "   coalesce((SELECT sum(v.merchant_amount_minor)"
                + "             FROM ledger.merchant_payable_movements_view v"
                + "             WHERE v.merchant_id = m.merchant_id), 0) AS payments,"
                + "   coalesce((SELECT sum(x.amount) FROM payable x"
                + "             WHERE x.account_id = m.payable_account_id"
                + "               AND x.kind NOT IN ('PAYOUT', 'PAYOUT_REVERSAL')"
                + "               AND NOT EXISTS (SELECT 1 FROM ledger.merchant_payable_movements_view v"
                + "                               WHERE v.transaction_id = x.transaction_id)), 0)"
                + "     AS other,"
                + "   coalesce((SELECT sum(p.amount_minor) FROM ledger.payouts p"
                + "             WHERE p.merchant_id = m.merchant_id AND p.status IN "
                + LIVE
                + "), 0) AS payouts"
                + " FROM ledger.merchants_view m"
                + " JOIN ledger.account_balances_view b ON b.account_id = m.payable_account_id"
                + " WHERE m.ledger_id = :ledger"
                + " ORDER BY m.merchant_id")
        .param("ledger", ledgerId.value())
        .query((rs, row) -> {
          long balance = rs.getLong("posted_minor");
          long payments = rs.getLong("payments");
          long other = rs.getLong("other");
          long payouts = rs.getLong("payouts");
          if (balance == payments + other - payouts) {
            return null;
          }
          return new ConsistencyIssue(
              "PAYABLE_DIFFERS_FROM_MOVEMENTS",
              Map.of(
                  "merchantId", rs.getString("merchant_id"),
                  "balance", Long.toString(balance),
                  "payments", Long.toString(payments),
                  "other", Long.toString(other),
                  "livePayouts", Long.toString(payouts)));
        })
        .list()
        .stream()
        .filter(java.util.Objects::nonNull)
        .limit(limit)
        .toList();
  }

  /**
   * Payouts-in-transit accounts whose balance differs from the sum of the CREATED, SUBMITTED and
   * PAID payouts in their ledger and currency that no matched bank statement line has cleared yet.
   * PAID payouts stay in transit until the bank statement that shows the cash is reconciled.
   */
  public List<ConsistencyIssue> inTransitEquation(LedgerId ledgerId, int limit) {
    return jdbc
        .sql(
            "SELECT t.account_id, t.currency, t.posted_minor,"
                + " coalesce((SELECT sum(p.amount_minor) FROM ledger.payouts p"
                + "           WHERE p.ledger_id = t.ledger_id AND p.currency = t.currency"
                + "             AND p.status IN "
                + LIVE
                + "             AND NOT EXISTS (SELECT 1 FROM ledger.cleared_payouts_view c"
                + "                             WHERE c.payout_id = p.id)"
                + "), 0) AS payouts"
                + " FROM ledger.account_balances_view t"
                + " WHERE t.ledger_id = :ledger AND t.system_role = 'PAYOUTS_IN_TRANSIT'"
                + " ORDER BY t.account_id LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            rs.getLong("posted_minor") == rs.getLong("payouts")
                ? null
                : new ConsistencyIssue(
                    "IN_TRANSIT_DIFFERS_FROM_PAYOUTS",
                    Map.of(
                        "accountId", rs.getString("account_id"),
                        "currency", rs.getString("currency"),
                        "balance", Long.toString(rs.getLong("posted_minor")),
                        "livePayouts", Long.toString(rs.getLong("payouts")))))
        .list()
        .stream()
        .filter(java.util.Objects::nonNull)
        .toList();
  }

  /** Payout files whose count or total differ from their member payouts, or that have none. */
  public List<ConsistencyIssue> fileTotals(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT f.id, f.payout_count, f.total_minor,"
                + " count(p.id) AS n, coalesce(sum(p.amount_minor), 0) AS total"
                + " FROM ledger.payout_files f LEFT JOIN ledger.payouts p ON p.payout_file_id = f.id"
                + " WHERE f.ledger_id = :ledger GROUP BY f.id"
                + " HAVING f.payout_count <> count(p.id)"
                + "     OR f.total_minor <> coalesce(sum(p.amount_minor), 0)"
                + " ORDER BY f.id LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            new ConsistencyIssue(
                "FILE_DIFFERS_FROM_PAYOUTS",
                Map.of(
                    "payoutFileId", rs.getString("id"),
                    "file", rs.getInt("payout_count") + "/" + rs.getLong("total_minor"),
                    "payouts", rs.getLong("n") + "/" + rs.getLong("total"))))
        .list();
  }
}
