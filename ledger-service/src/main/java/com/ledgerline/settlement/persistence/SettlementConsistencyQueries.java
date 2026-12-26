package com.ledgerline.settlement.persistence;

import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import java.util.List;
import java.util.Map;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * Settlement checks for the verifier, computed from the tables independently of the database
 * triggers that enforce the same rules. They run in the verifier's snapshot transaction.
 */
@Repository
public class SettlementConsistencyQueries {

  private final JdbcClient jdbc;

  SettlementConsistencyQueries(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** Source transactions in more than one settlement item. */
  public List<ConsistencyIssue> duplicateSources(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT s.source_transaction_id, count(*) AS items"
                + " FROM ledger.settlement_items s"
                + " JOIN ledger.settlement_batches b ON b.id = s.batch_id"
                + " WHERE b.ledger_id = :ledger"
                + " GROUP BY s.source_transaction_id HAVING count(*) > 1"
                + " ORDER BY s.source_transaction_id LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            new ConsistencyIssue(
                "SOURCE_SETTLED_" + rs.getLong("items") + "_TIMES",
                Map.of("transactionId", rs.getString("source_transaction_id"))))
        .list();
  }

  /** Closed batches whose totals or item count differ from their items, or are not consistent. */
  public List<ConsistencyIssue> batchTotals(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT b.id, b.gross_minor, b.fee_minor, b.net_minor, b.item_count,"
                + " coalesce(sum(s.gross_minor), 0) AS gross,"
                + " coalesce(sum(s.processor_fee_minor), 0) AS fee,"
                + " coalesce(sum(s.net_minor), 0) AS net, count(s.id) AS items"
                + " FROM ledger.settlement_batches b"
                + " LEFT JOIN ledger.settlement_items s ON s.batch_id = b.id"
                + " WHERE b.ledger_id = :ledger AND b.status = 'CLOSED'"
                + " GROUP BY b.id"
                + " HAVING b.gross_minor <> coalesce(sum(s.gross_minor), 0)"
                + "     OR b.fee_minor <> coalesce(sum(s.processor_fee_minor), 0)"
                + "     OR b.net_minor <> coalesce(sum(s.net_minor), 0)"
                + "     OR b.item_count <> count(s.id)"
                + " ORDER BY b.id LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            new ConsistencyIssue(
                "TOTALS_DIFFER_FROM_ITEMS",
                Map.of(
                    "batchId",
                    rs.getString("id"),
                    "batchTotals",
                    rs.getLong("gross_minor")
                        + "/"
                        + rs.getLong("fee_minor")
                        + "/"
                        + rs.getLong("net_minor")
                        + "/"
                        + rs.getInt("item_count"),
                    "itemTotals",
                    rs.getLong("gross")
                        + "/"
                        + rs.getLong("fee")
                        + "/"
                        + rs.getLong("net")
                        + "/"
                        + rs.getLong("items"))))
        .list();
  }

  /**
   * Closed batches whose SETTLEMENT transaction does not move exactly their totals: a credit of the
   * gross to the processor receivable (a debit when negative), a debit of the net to settlement
   * clearing (a credit when negative) and a debit of the fee to processor fee expense, nothing
   * else; or that moved money without a POSTED SETTLEMENT transaction; and SETTLEMENT transactions
   * that no closed batch records.
   */
  public List<ConsistencyIssue> settlementPostings(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "WITH closed AS ("
                + "  SELECT b.id, b.ledger_id, b.currency, b.gross_minor, b.fee_minor,"
                + "         b.net_minor, b.settlement_transaction_id AS txn,"
                + "         p.receivable_account_id AS receivable,"
                + "         (SELECT a.id FROM ledger.accounts_view a WHERE a.ledger_id = b.ledger_id"
                + "            AND a.currency = b.currency"
                + "            AND a.system_role = 'SETTLEMENT_CLEARING') AS clearing,"
                + "         (SELECT a.id FROM ledger.accounts_view a WHERE a.ledger_id = b.ledger_id"
                + "            AND a.currency = b.currency"
                + "            AND a.system_role = 'PROCESSOR_FEE_EXPENSE') AS expense"
                + "  FROM ledger.settlement_batches b"
                + "  JOIN ledger.processors_view p ON p.id = b.processor_id"
                + "  WHERE b.ledger_id = :ledger AND b.status = 'CLOSED'),"
                + " expected AS ("
                + "  SELECT id, receivable AS account_id,"
                + "         CASE WHEN gross_minor > 0 THEN 'CREDIT' ELSE 'DEBIT' END AS direction,"
                + "         abs(gross_minor) AS amount, currency"
                + "  FROM closed WHERE gross_minor <> 0"
                + "  UNION ALL"
                + "  SELECT id, clearing, CASE WHEN net_minor > 0 THEN 'DEBIT' ELSE 'CREDIT' END,"
                + "         abs(net_minor), currency FROM closed WHERE net_minor <> 0"
                + "  UNION ALL"
                + "  SELECT id, expense, 'DEBIT', fee_minor, currency"
                + "  FROM closed WHERE fee_minor <> 0),"
                + " actual AS ("
                + "  SELECT c.id, e.account_id, e.direction, e.amount_minor AS amount, e.currency"
                + "  FROM closed c"
                + "  JOIN ledger.ledger_transactions_view t ON t.id = c.txn"
                + "   AND t.status = 'POSTED' AND t.kind = 'SETTLEMENT'"
                + "  JOIN ledger.entries_view e ON e.transaction_id = c.txn AND e.status = 'POSTED'),"
                + " differences AS ("
                + "  (SELECT * FROM expected EXCEPT ALL SELECT * FROM actual)"
                + "  UNION ALL"
                + "  (SELECT * FROM actual EXCEPT ALL SELECT * FROM expected))"
                + " SELECT id::text AS subject, 'BATCH' AS kind,"
                + "        CASE WHEN bool_or(account_id IS NULL) THEN 'SETTLEMENT_ACCOUNT_MISSING'"
                + "             ELSE 'POSTING_DIFFERS_FROM_TOTALS' END AS reason"
                + " FROM differences GROUP BY id"
                + " UNION ALL"
                + " SELECT t.id::text, 'TRANSACTION', 'SETTLEMENT_WITHOUT_BATCH'"
                + " FROM ledger.ledger_transactions_view t"
                + " WHERE t.ledger_id = :ledger AND t.kind = 'SETTLEMENT'"
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.settlement_batches b"
                + "                   WHERE b.settlement_transaction_id = t.id"
                + "                     AND b.status = 'CLOSED')"
                + " ORDER BY 1 LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("limit", limit)
        .query((rs, row) ->
            new ConsistencyIssue(
                rs.getString("reason"),
                Map.of(
                    "BATCH".equals(rs.getString("kind")) ? "batchId" : "transactionId",
                    rs.getString("subject"))))
        .list();
  }

  /**
   * Processors whose receivable balance differs from the card captures recorded against it, less
   * successful refunds, less the gross of its closed settlement batches.
   */
  public List<ConsistencyIssue> receivableEquation(LedgerId ledgerId, int limit) {
    return jdbc
        .sql(
            "SELECT p.id, p.code, p.receivable_account_id,"
                + " (SELECT coalesce(sum(CASE e.direction WHEN 'DEBIT' THEN e.amount_minor"
                + "                                        ELSE -e.amount_minor END), 0)"
                + "  FROM ledger.entries_view e"
                + "  WHERE e.account_id = p.receivable_account_id AND e.status = 'POSTED')"
                + "   AS balance,"
                + " (SELECT coalesce(sum(i.captured_amount_minor), 0)"
                + "  FROM ledger.payment_intents_view i"
                + "  WHERE i.processor_id = p.id AND i.method = 'CARD'"
                + "    AND i.capture_transaction_id IS NOT NULL) AS captured,"
                + " (SELECT coalesce(sum(r.amount_minor), 0)"
                + "  FROM ledger.payment_refunds_view r"
                + "  JOIN ledger.payment_intents_view i ON i.id = r.payment_id"
                + "  WHERE i.processor_id = p.id AND i.method = 'CARD'"
                + "    AND r.status = 'SUCCEEDED') AS refunded,"
                + " (SELECT coalesce(sum(b.gross_minor), 0)"
                + "  FROM ledger.settlement_batches b"
                + "  WHERE b.processor_id = p.id AND b.status = 'CLOSED') AS settled"
                + " FROM ledger.processors_view p"
                + " WHERE p.ledger_id = :ledger"
                + " ORDER BY p.code")
        .param("ledger", ledgerId.value())
        .query((rs, row) -> {
          long balance = rs.getLong("balance");
          long expected = rs.getLong("captured") - rs.getLong("refunded") - rs.getLong("settled");
          return balance == expected
              ? null
              : new ConsistencyIssue(
                  "RECEIVABLE_DIFFERS",
                  Map.of(
                      "processorId", rs.getString("id"),
                      "processor", rs.getString("code"),
                      "accountId", rs.getString("receivable_account_id"),
                      "balance", Long.toString(balance),
                      "expected", Long.toString(expected)));
        })
        .list()
        .stream()
        .filter(java.util.Objects::nonNull)
        .limit(limit)
        .toList();
  }
}
