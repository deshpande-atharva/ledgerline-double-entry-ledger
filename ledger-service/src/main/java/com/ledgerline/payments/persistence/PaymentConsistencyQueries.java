package com.ledgerline.payments.persistence;

import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.domain.OverduePayment;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * Independent re-checks of payments against the ledger, for the verifier. Each query recomputes a
 * rule from the stored rows rather than trusting the database triggers that enforce it.
 */
@Repository
public class PaymentConsistencyQueries {

  private final JdbcClient jdbc;

  PaymentConsistencyQueries(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /**
   * Captured card payments whose capture transaction is missing, not a POSTED PAYMENT_CAPTURE, or
   * does not move exactly the gross amount from the processor receivable to the merchant payable
   * (net of the fee) and fee revenue (the fee), with zero lines omitted.
   */
  public List<ConsistencyIssue> cardCaptureIssues(LedgerId ledgerId, int limit) {
    return issues(
        "SELECT payment_id, reason FROM ("
            + " SELECT p.id AS payment_id, CASE"
            + "   WHEN t.id IS NULL THEN 'CAPTURE_TRANSACTION_MISSING'"
            + "   WHEN t.status <> 'POSTED' OR t.kind <> 'PAYMENT_CAPTURE'"
            + "     THEN 'CAPTURE_TRANSACTION_INVALID'"
            + "   WHEN p.fee_minor < 0 OR p.fee_minor > p.captured_amount_minor"
            + "     OR p.captured_amount_minor > p.amount_minor THEN 'AMOUNTS_INVALID'"
            + "   WHEN l.gross <> 1"
            + "     OR l.net <> CASE WHEN p.captured_amount_minor > p.fee_minor THEN 1 ELSE 0 END"
            + "     OR l.fee <> CASE WHEN p.fee_minor > 0 THEN 1 ELSE 0 END"
            + "     OR l.total <> l.gross + l.net + l.fee THEN 'CAPTURE_LINES_MISMATCH'"
            + "   END AS reason"
            + " FROM ledger.payment_intents p"
            + " JOIN ledger.processors pr ON pr.id = p.processor_id"
            + " JOIN ledger.merchants m ON m.id = p.merchant_id"
            + " LEFT JOIN ledger.ledger_transactions t ON t.id = p.capture_transaction_id"
            + " LEFT JOIN LATERAL ("
            + "   SELECT count(*) AS total,"
            + "     count(*) FILTER (WHERE e.status = 'POSTED' AND e.currency = p.currency"
            + "       AND e.account_id = pr.receivable_account_id AND e.direction = 'DEBIT'"
            + "       AND e.amount_minor = p.captured_amount_minor) AS gross,"
            + "     count(*) FILTER (WHERE e.status = 'POSTED' AND e.currency = p.currency"
            + "       AND e.account_id = m.payable_account_id AND e.direction = 'CREDIT'"
            + "       AND e.amount_minor = p.captured_amount_minor - p.fee_minor) AS net,"
            + "     count(*) FILTER (WHERE e.status = 'POSTED' AND e.currency = p.currency"
            + "       AND e.account_id = p.fee_account_id AND e.direction = 'CREDIT'"
            + "       AND e.amount_minor = p.fee_minor) AS fee"
            + "   FROM ledger.entries e WHERE e.transaction_id = t.id) l ON true"
            + " WHERE p.ledger_id = :ledgerId AND p.method = 'CARD'"
            + "   AND p.status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')"
            + ") x WHERE reason IS NOT NULL ORDER BY payment_id LIMIT :limit",
        ledgerId,
        limit);
  }

  /**
   * Ledger effects without a confirmed outcome: a payment never captured that records capture or
   * fee transactions, a payment transaction no captured payment records, a hold on a wallet payment
   * that was never authorized, a hold managed by payments that no payment owns, or a captured or
   * authorized card payment with no successful processor answer for that operation.
   */
  public List<ConsistencyIssue> unconfirmedEffectIssues(LedgerId ledgerId, int limit) {
    return jdbc.sql(
            "SELECT subject_type, subject_id, reason FROM ("
                + " SELECT 'paymentId' AS subject_type, p.id AS subject_id,"
                + "   'EFFECT_WITHOUT_CAPTURE' AS reason"
                + " FROM ledger.payment_intents p"
                + " WHERE p.ledger_id = :ledgerId"
                + "   AND p.status NOT IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')"
                + "   AND (p.capture_transaction_id IS NOT NULL OR p.fee_transaction_id IS NOT NULL"
                + "     OR p.captured_amount_minor IS NOT NULL)"
                + " UNION ALL"
                + " SELECT 'transactionId', t.id, 'UNRECORDED_PAYMENT_TRANSACTION'"
                + " FROM ledger.ledger_transactions t"
                + " WHERE t.ledger_id = :ledgerId AND t.kind IN ('PAYMENT_CAPTURE', 'PAYMENT_FEE')"
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.payment_intents p"
                + "     WHERE p.status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')"
                + "       AND t.id IN (p.capture_transaction_id, p.fee_transaction_id))"
                + " UNION ALL"
                + " SELECT 'paymentId', p.id, 'HOLD_WITHOUT_AUTHORIZATION'"
                + " FROM ledger.payment_intents p"
                + " WHERE p.ledger_id = :ledgerId AND p.method = 'WALLET' AND p.hold_id IS NOT NULL"
                + "   AND p.status NOT IN ('AUTHORIZED', 'CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED',"
                + "     'CANCELED', 'EXPIRED')"
                + " UNION ALL"
                + " SELECT 'holdId', h.id, 'MANAGED_HOLD_WITHOUT_PAYMENT'"
                + " FROM ledger.holds h"
                + " WHERE h.ledger_id = :ledgerId AND h.managed_by IS NOT NULL"
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.payment_intents p WHERE p.hold_id = h.id)"
                + " UNION ALL"
                + " SELECT 'paymentId', p.id, 'AUTHORIZATION_NOT_CONFIRMED'"
                + " FROM ledger.payment_intents p"
                + " WHERE p.ledger_id = :ledgerId AND p.method = 'CARD'"
                + "   AND p.status IN ('AUTHORIZED', 'CAPTURING', 'CAPTURE_UNKNOWN', 'CAPTURED',"
                + "     'PARTIALLY_REFUNDED', 'REFUNDED', 'CANCELING', 'CANCEL_UNKNOWN', 'CANCELED',"
                + "     'EXPIRED')"
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.payment_attempts a"
                + "     WHERE a.payment_id = p.id AND a.operation = 'AUTHORIZE'"
                + "       AND a.outcome = 'SUCCEEDED')"
                + " UNION ALL"
                + " SELECT 'paymentId', p.id, 'CAPTURE_NOT_CONFIRMED'"
                + " FROM ledger.payment_intents p"
                + " WHERE p.ledger_id = :ledgerId AND p.method = 'CARD'"
                + "   AND p.status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')"
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.payment_attempts a"
                + "     WHERE a.payment_id = p.id AND a.operation = 'CAPTURE'"
                + "       AND a.outcome = 'SUCCEEDED' AND a.amount_minor = p.captured_amount_minor)"
                + ") x ORDER BY subject_id LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) ->
            new ConsistencyIssue(
                rs.getString("reason"),
                Map.of(rs.getString("subject_type"), rs.getString("subject_id"))))
        .list();
  }

  /**
   * Wallet payments whose hold does not match them (accounts, amount, an owner other than payments,
   * or a state other than the payment's: AUTHORIZED with AUTHORIZED, EXPIRED with EXPIRED, captured
   * with CAPTURED for the captured amount, CANCELED with RELEASED), or whose fee transaction does
   * not move exactly the fee from the merchant payable to fee revenue.
   */
  public List<ConsistencyIssue> walletIssues(LedgerId ledgerId, int limit) {
    return issues(
        "SELECT payment_id, reason FROM ("
            + " SELECT p.id AS payment_id, CASE"
            + "   WHEN p.hold_id IS NOT NULL AND (h.source_account_id <> p.wallet_account_id"
            + "     OR h.destination_account_id <> m.payable_account_id"
            + "     OR h.authorized_amount_minor <> p.amount_minor OR h.currency <> p.currency"
            + "     OR h.managed_by IS DISTINCT FROM 'PAYMENTS'"
            + "     OR NOT ((p.status = 'AUTHORIZED' AND h.state = 'AUTHORIZED')"
            + "       OR (p.status = 'EXPIRED' AND h.state = 'EXPIRED')"
            + "       OR (p.status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED') AND h.state = 'CAPTURED'"
            + "         AND h.captured_amount_minor = p.captured_amount_minor)"
            + "       OR (p.status = 'CANCELED' AND h.state = 'RELEASED')))"
            + "     THEN 'HOLD_MISMATCH'"
            + "   WHEN p.status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')"
            + "     AND (p.fee_minor > 0) <> (p.fee_transaction_id IS NOT NULL)"
            + "     THEN 'FEE_TRANSACTION_MISSING'"
            + "   WHEN p.fee_transaction_id IS NOT NULL AND (ft.status <> 'POSTED'"
            + "     OR ft.kind <> 'PAYMENT_FEE' OR fl.total <> 2 OR fl.debit <> 1 OR fl.credit <> 1)"
            + "     THEN 'FEE_LINES_MISMATCH'"
            + "   END AS reason"
            + " FROM ledger.payment_intents p"
            + " JOIN ledger.merchants m ON m.id = p.merchant_id"
            + " LEFT JOIN ledger.holds h ON h.id = p.hold_id"
            + " LEFT JOIN ledger.ledger_transactions ft ON ft.id = p.fee_transaction_id"
            + " LEFT JOIN LATERAL ("
            + "   SELECT count(*) AS total,"
            + "     count(*) FILTER (WHERE e.status = 'POSTED' AND e.direction = 'DEBIT'"
            + "       AND e.account_id = m.payable_account_id AND e.amount_minor = p.fee_minor)"
            + "       AS debit,"
            + "     count(*) FILTER (WHERE e.status = 'POSTED' AND e.direction = 'CREDIT'"
            + "       AND e.account_id = p.fee_account_id AND e.amount_minor = p.fee_minor)"
            + "       AS credit"
            + "   FROM ledger.entries e WHERE e.transaction_id = ft.id) fl ON true"
            + " WHERE p.ledger_id = :ledgerId AND p.method = 'WALLET'"
            + ") x WHERE reason IS NOT NULL ORDER BY payment_id LIMIT :limit",
        ledgerId,
        limit);
  }

  /**
   * Attempts sent to a processor other than the payment's, and payments with more than one request
   * outstanding.
   */
  public List<ConsistencyIssue> processorAssignmentIssues(LedgerId ledgerId, int limit) {
    return issues(
        "SELECT payment_id, reason FROM ("
            + " SELECT DISTINCT p.id AS payment_id, 'ATTEMPT_TO_OTHER_PROCESSOR' AS reason"
            + " FROM ledger.payment_intents p JOIN ledger.payment_attempts a ON a.payment_id = p.id"
            + " WHERE p.ledger_id = :ledgerId AND a.processor_id IS DISTINCT FROM p.processor_id"
            + " UNION ALL"
            + " SELECT p.id, 'SEVERAL_REQUESTS_PENDING'"
            + " FROM ledger.payment_intents p JOIN ledger.payment_attempts a ON a.payment_id = p.id"
            + " WHERE p.ledger_id = :ledgerId AND a.outcome = 'PENDING'"
            + " GROUP BY p.id HAVING count(*) > 1"
            + ") x ORDER BY payment_id LIMIT :limit",
        ledgerId,
        limit);
  }

  public List<OverduePayment> overdueInFlight(LedgerId ledgerId, Instant before, int limit) {
    return jdbc.sql(
            "SELECT id, status, updated_at FROM ledger.payment_intents"
                + " WHERE ledger_id = :ledgerId"
                + "   AND status IN ('AUTHORIZING', 'CAPTURING', 'CANCELING')"
                + "   AND updated_at < :before ORDER BY updated_at LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("before", PaymentRepository.sql(before))
        .param("limit", limit)
        .query((rs, n) ->
            new OverduePayment(
                rs.getString("id"),
                rs.getString("status"),
                PaymentRepository.instant(rs, "updated_at")))
        .list();
  }

  private List<ConsistencyIssue> issues(String sql, LedgerId ledgerId, int limit) {
    return jdbc.sql(sql)
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) ->
            new ConsistencyIssue(
                rs.getString("reason"), Map.of("paymentId", rs.getString("payment_id"))))
        .list();
  }
}
