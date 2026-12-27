package com.ledgerline.payments.persistence;

import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.domain.OverduePayment;
import com.ledgerline.payments.domain.PaymentSnapshot;
import com.ledgerline.payments.domain.PaymentStatus;
import com.ledgerline.payments.domain.ReviewSeverity;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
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

  public List<PaymentSnapshot> snapshots(Optional<UUID> merchantId) {
    return jdbc.sql(
            "SELECT p.id, p.merchant_id, p.status, p.captured_amount_minor, p.fee_minor,"
                + " coalesce((SELECT sum(r.amount_minor) FROM ledger.payment_refunds r"
                + "   WHERE r.payment_id = p.id AND r.status = 'SUCCEEDED'), 0) AS refunded"
                + " FROM ledger.payment_intents p"
                + " WHERE CAST(:merchant AS uuid) IS NULL OR p.merchant_id = :merchant")
        .param("merchant", merchantId.orElse(null))
        .query((rs, n) ->
            new PaymentSnapshot(
                rs.getObject("id", UUID.class),
                rs.getObject("merchant_id", UUID.class),
                PaymentStatus.valueOf(rs.getString("status")),
                Optional.ofNullable(rs.getObject("captured_amount_minor", Long.class)),
                Optional.ofNullable(rs.getObject("fee_minor", Long.class)),
                rs.getLong("refunded")))
        .list();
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
            + " LEFT JOIN ledger.ledger_transactions_view t ON t.id = p.capture_transaction_id"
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
            + "   FROM ledger.entries_view e WHERE e.transaction_id = t.id) l ON true"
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
   * authorized card payment with neither a successful processor answer for that operation nor an
   * applied, signed processor callback reporting its success, which is how an operation left
   * unknown by a crash or timeout may be resolved.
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
                + " FROM ledger.ledger_transactions_view t"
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
                + " FROM ledger.holds_view h"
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
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.processor_callbacks c"
                + "     JOIN ledger.payment_attempts a ON a.id = c.attempt_id"
                + "     WHERE c.payment_id = p.id AND c.status = 'APPLIED' AND a.operation = 'AUTHORIZE'"
                + "       AND c.raw_body::jsonb ->> 'outcome' = 'SUCCEEDED')"
                + " UNION ALL"
                + " SELECT 'paymentId', p.id, 'CAPTURE_NOT_CONFIRMED'"
                + " FROM ledger.payment_intents p"
                + " WHERE p.ledger_id = :ledgerId AND p.method = 'CARD'"
                + "   AND p.status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')"
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.payment_attempts a"
                + "     WHERE a.payment_id = p.id AND a.operation = 'CAPTURE'"
                + "       AND a.outcome = 'SUCCEEDED' AND a.amount_minor = p.captured_amount_minor)"
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.processor_callbacks c"
                + "     JOIN ledger.payment_attempts a ON a.id = c.attempt_id"
                + "     WHERE c.payment_id = p.id AND c.status = 'APPLIED' AND a.operation = 'CAPTURE'"
                + "       AND a.amount_minor = p.captured_amount_minor"
                + "       AND c.raw_body::jsonb ->> 'outcome' = 'SUCCEEDED')"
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
   * Wallet payments whose hold does not match them in accounts, amount or owner (HOLD_MISMATCH) or
   * in state (HOLD_STATE_MISMATCH: AUTHORIZED with AUTHORIZED, EXPIRED with EXPIRED, captured with
   * CAPTURED for the captured amount, CANCELED with RELEASED), or whose fee transaction does not
   * move exactly the fee from the merchant payable to fee revenue.
   */
  public List<ConsistencyIssue> walletIssues(LedgerId ledgerId, int limit) {
    return issues(
        "SELECT payment_id, reason FROM ("
            + " SELECT p.id AS payment_id, CASE"
            + "   WHEN p.hold_id IS NOT NULL AND (h.source_account_id <> p.wallet_account_id"
            + "     OR h.destination_account_id <> m.payable_account_id"
            + "     OR h.authorized_amount_minor <> p.amount_minor OR h.currency <> p.currency"
            + "     OR h.managed_by IS DISTINCT FROM 'PAYMENTS')"
            + "     THEN 'HOLD_MISMATCH'"
            + "   WHEN p.hold_id IS NOT NULL"
            + "     AND NOT ((p.status = 'AUTHORIZED' AND h.state = 'AUTHORIZED')"
            + "       OR (p.status = 'EXPIRED' AND h.state = 'EXPIRED')"
            + "       OR (p.status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED') AND h.state = 'CAPTURED'"
            + "         AND h.captured_amount_minor = p.captured_amount_minor)"
            + "       OR (p.status = 'CANCELED' AND h.state = 'RELEASED'))"
            + "     THEN 'HOLD_STATE_MISMATCH'"
            + "   WHEN p.status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')"
            + "     AND (p.fee_minor > 0) <> (p.fee_transaction_id IS NOT NULL)"
            + "     THEN 'FEE_TRANSACTION_MISSING'"
            + "   WHEN p.fee_transaction_id IS NOT NULL AND (ft.status <> 'POSTED'"
            + "     OR ft.kind <> 'PAYMENT_FEE' OR fl.total <> 2 OR fl.debit <> 1 OR fl.credit <> 1)"
            + "     THEN 'FEE_LINES_MISMATCH'"
            + "   END AS reason"
            + " FROM ledger.payment_intents p"
            + " JOIN ledger.merchants m ON m.id = p.merchant_id"
            + " LEFT JOIN ledger.holds_view h ON h.id = p.hold_id"
            + " LEFT JOIN ledger.ledger_transactions_view ft ON ft.id = p.fee_transaction_id"
            + " LEFT JOIN LATERAL ("
            + "   SELECT count(*) AS total,"
            + "     count(*) FILTER (WHERE e.status = 'POSTED' AND e.direction = 'DEBIT'"
            + "       AND e.account_id = m.payable_account_id AND e.amount_minor = p.fee_minor)"
            + "       AS debit,"
            + "     count(*) FILTER (WHERE e.status = 'POSTED' AND e.direction = 'CREDIT'"
            + "       AND e.account_id = p.fee_account_id AND e.amount_minor = p.fee_minor)"
            + "       AS credit"
            + "   FROM ledger.entries_view e WHERE e.transaction_id = ft.id) fl ON true"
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

  public List<OverduePayment> overdueInFlight(
      LedgerId ledgerId, Instant before, Instant escalateBefore, int limit) {
    return jdbc.sql(
            "SELECT id, status, updated_at FROM ledger.payment_intents"
                + " WHERE ledger_id = :ledgerId"
                + "   AND status IN ('AUTHORIZING', 'CAPTURING', 'CANCELING')"
                + "   AND updated_at < :before ORDER BY updated_at LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("before", PaymentRepository.sql(before))
        .param("limit", limit)
        .query((rs, n) -> {
          Instant since = PaymentRepository.instant(rs, "updated_at");
          return new OverduePayment(
              rs.getString("id"), rs.getString("status"), since, since.isBefore(escalateBefore));
        })
        .list();
  }

  /**
   * Refund limits and derived statuses: refunds that have not failed exceeding the captured amount,
   * refunds of a payment never captured, and a captured payment whose status is not the one its
   * succeeded refunds lead to (CAPTURED, PARTIALLY_REFUNDED or REFUNDED).
   */
  public List<ConsistencyIssue> refundLimitIssues(LedgerId ledgerId, int limit) {
    return subjectIssues(
        "SELECT subject_type, subject_id, reason FROM ("
            + " SELECT 'paymentId' AS subject_type, p.id AS subject_id,"
            + "   'REFUNDS_EXCEED_CAPTURED' AS reason"
            + " FROM ledger.payment_intents p JOIN ledger.payment_refunds r ON r.payment_id = p.id"
            + " WHERE p.ledger_id = :ledgerId"
            + "   AND p.status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')"
            + " GROUP BY p.id, p.captured_amount_minor"
            + " HAVING coalesce(sum(r.amount_minor) FILTER (WHERE r.status <> 'FAILED'), 0)"
            + "   > p.captured_amount_minor"
            + " UNION ALL"
            + " SELECT 'paymentId', p.id, 'REFUND_OF_UNCAPTURED_PAYMENT'"
            + " FROM ledger.payment_intents p"
            + " WHERE p.ledger_id = :ledgerId"
            + "   AND p.status NOT IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')"
            + "   AND EXISTS (SELECT 1 FROM ledger.payment_refunds r WHERE r.payment_id = p.id)"
            + " UNION ALL"
            + " SELECT 'paymentId', p.id, 'STATUS_NOT_DERIVED_FROM_REFUNDS'"
            + " FROM ledger.payment_intents p"
            + " CROSS JOIN LATERAL ("
            + "   SELECT coalesce(sum(r.amount_minor) FILTER (WHERE r.status = 'SUCCEEDED'), 0)"
            + "     AS refunded"
            + "   FROM ledger.payment_refunds r WHERE r.payment_id = p.id) s"
            + " WHERE p.ledger_id = :ledgerId"
            + "   AND p.status IN ('CAPTURED', 'PARTIALLY_REFUNDED', 'REFUNDED')"
            + "   AND p.status <> CASE WHEN s.refunded = 0 THEN 'CAPTURED'"
            + "     WHEN s.refunded < p.captured_amount_minor THEN 'PARTIALLY_REFUNDED'"
            + "     ELSE 'REFUNDED' END"
            + ") x ORDER BY subject_id LIMIT :limit",
        ledgerId,
        limit);
  }

  /**
   * Refund ledger effects without confirmation: a succeeded refund whose transaction is missing,
   * not a POSTED REFUND, or does not move exactly the refund amount from the merchant payable to
   * the processor receivable (card) or the customer's wallet (wallet); a refund that has not
   * succeeded but records a transaction; and a REFUND transaction no succeeded refund records.
   */
  public List<ConsistencyIssue> refundEffectIssues(LedgerId ledgerId, int limit) {
    return subjectIssues(
        "SELECT subject_type, subject_id, reason FROM ("
            + " SELECT 'refundId' AS subject_type, r.id AS subject_id,"
            + "   'REFUND_POSTING_MISMATCH' AS reason"
            + " FROM ledger.payment_refunds r"
            + " JOIN ledger.payment_intents p ON p.id = r.payment_id"
            + " JOIN ledger.merchants m ON m.id = p.merchant_id"
            + " LEFT JOIN ledger.processors pr ON pr.id = p.processor_id"
            + " LEFT JOIN ledger.ledger_transactions_view t ON t.id = r.refund_transaction_id"
            + " LEFT JOIN LATERAL ("
            + "   SELECT count(*) AS total,"
            + "     count(*) FILTER (WHERE e.status = 'POSTED' AND e.direction = 'DEBIT'"
            + "       AND e.account_id = m.payable_account_id AND e.currency = p.currency"
            + "       AND e.amount_minor = r.amount_minor) AS debit,"
            + "     count(*) FILTER (WHERE e.status = 'POSTED' AND e.direction = 'CREDIT'"
            + "       AND e.account_id = CASE WHEN p.method = 'CARD' THEN pr.receivable_account_id"
            + "         ELSE p.wallet_account_id END"
            + "       AND e.currency = p.currency AND e.amount_minor = r.amount_minor) AS credit"
            + "   FROM ledger.entries_view e WHERE e.transaction_id = t.id) l ON true"
            + " WHERE p.ledger_id = :ledgerId AND r.status = 'SUCCEEDED'"
            + "   AND (t.id IS NULL OR t.status <> 'POSTED' OR t.kind <> 'REFUND'"
            + "     OR l.total <> 2 OR l.debit <> 1 OR l.credit <> 1)"
            + " UNION ALL"
            + " SELECT 'refundId', r.id, 'EFFECT_WITHOUT_CONFIRMED_REFUND'"
            + " FROM ledger.payment_refunds r JOIN ledger.payment_intents p ON p.id = r.payment_id"
            + " WHERE p.ledger_id = :ledgerId AND r.status <> 'SUCCEEDED'"
            + "   AND r.refund_transaction_id IS NOT NULL"
            + " UNION ALL"
            + " SELECT 'transactionId', t.id, 'UNRECORDED_REFUND_TRANSACTION'"
            + " FROM ledger.ledger_transactions_view t"
            + " WHERE t.ledger_id = :ledgerId AND t.kind = 'REFUND'"
            + "   AND NOT EXISTS (SELECT 1 FROM ledger.payment_refunds r"
            + "     WHERE r.refund_transaction_id = t.id AND r.status = 'SUCCEEDED')"
            + ") x ORDER BY subject_id LIMIT :limit",
        ledgerId,
        limit);
  }

  /**
   * Callbacks matched to a payment of the ledger that need review: contradicting a recorded
   * outcome, or still pending after the warning threshold. Callbacks matching no payment belong to
   * their processor integration only (see {@link #integrationReviewItems}).
   */
  public List<ConsistencyIssue> callbackReviewItems(
      LedgerId ledgerId, Instant pendingBefore, int limit) {
    return jdbc.sql(
            "SELECT c.id, c.status, c.processor_code, c.received_at FROM"
                + " ledger.processor_callbacks c"
                + " JOIN ledger.payment_intents p ON p.id = c.payment_id"
                + " WHERE p.ledger_id = :ledgerId"
                + "   AND (c.status = 'CONFLICT'"
                + "     OR (c.status = 'PENDING' AND c.received_at < :pendingBefore))"
                + " ORDER BY c.received_at, c.id LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("pendingBefore", PaymentRepository.sql(pendingBefore))
        .param("limit", limit)
        .query(PaymentConsistencyQueries::callbackIssue)
        .list();
  }

  /**
   * Callbacks of a processor integration that match no payment and need review: unmatched after
   * their retry window, or still pending after the warning threshold.
   */
  public List<ConsistencyIssue> integrationReviewItems(
      String integrationCode, Instant pendingBefore, int limit) {
    return jdbc.sql(
            "SELECT c.id, c.status, c.processor_code, c.received_at FROM"
                + " ledger.processor_callbacks c"
                + " JOIN ledger.processor_integrations i ON i.id = c.integration_id"
                + " WHERE i.code = :code AND c.payment_id IS NULL"
                + "   AND ((c.status = 'UNMATCHED' AND c.next_retry_at IS NULL)"
                + "     OR (c.status = 'PENDING' AND c.received_at < :pendingBefore))"
                + " ORDER BY c.received_at, c.id LIMIT :limit")
        .param("code", integrationCode)
        .param("pendingBefore", PaymentRepository.sql(pendingBefore))
        .param("limit", limit)
        .query(PaymentConsistencyQueries::callbackIssue)
        .list();
  }

  /**
   * The number of open review items across the database, by severity: contradicting callbacks
   * (CRITICAL); unmatched callbacks past their retry window and unconfirmed fences older than
   * {@code fenceBefore} and payments in flight since before {@code escalateBefore} (HIGH);
   * callbacks pending since before {@code pendingBefore} and payments in flight since before {@code
   * inFlightBefore} but not before {@code escalateBefore} (MEDIUM).
   */
  public Map<ReviewSeverity, Long> reviewItemCounts(
      Instant pendingBefore, Instant fenceBefore, Instant inFlightBefore, Instant escalateBefore) {
    return jdbc.sql(
            "SELECT"
                + " (SELECT count(*) FROM ledger.processor_callbacks WHERE status = 'CONFLICT')"
                + "   AS critical,"
                + " (SELECT count(*) FROM ledger.processor_callbacks"
                + "   WHERE status = 'UNMATCHED' AND next_retry_at IS NULL)"
                + " + (SELECT count(*) FROM ledger.payment_intents WHERE status = 'FAILED'"
                + "   AND fence_state = 'PENDING' AND updated_at < :fenceBefore)"
                + " + (SELECT count(*) FROM ledger.payment_intents"
                + "   WHERE status IN ('AUTHORIZING', 'CAPTURING', 'CANCELING')"
                + "   AND updated_at < :escalateBefore) AS high,"
                + " (SELECT count(*) FROM ledger.processor_callbacks"
                + "   WHERE status = 'PENDING' AND received_at < :pendingBefore)"
                + " + (SELECT count(*) FROM ledger.payment_intents"
                + "   WHERE status IN ('AUTHORIZING', 'CAPTURING', 'CANCELING')"
                + "   AND updated_at < :inFlightBefore AND updated_at >= :escalateBefore)"
                + " AS medium")
        .param("pendingBefore", PaymentRepository.sql(pendingBefore))
        .param("fenceBefore", PaymentRepository.sql(fenceBefore))
        .param("inFlightBefore", PaymentRepository.sql(inFlightBefore))
        .param("escalateBefore", PaymentRepository.sql(escalateBefore))
        .query((rs, n) ->
            Map.of(
                ReviewSeverity.CRITICAL, rs.getLong("critical"),
                ReviewSeverity.HIGH, rs.getLong("high"),
                ReviewSeverity.MEDIUM, rs.getLong("medium")))
        .single();
  }

  private static ConsistencyIssue callbackIssue(java.sql.ResultSet rs, int row)
      throws java.sql.SQLException {
    return new ConsistencyIssue(
        rs.getString("status"),
        Map.of(
            "callbackId", rs.getString("id"),
            "processorCode", rs.getString("processor_code"),
            "receivedAt", PaymentRepository.instant(rs, "received_at").toString()));
  }

  /**
   * Failed card authorizations whose fence (a cancel under the authorization key) is still not
   * confirmed since before {@code before}: a late copy of the authorization could still be applied
   * at the processor.
   */
  public List<ConsistencyIssue> incompleteFences(LedgerId ledgerId, Instant before, int limit) {
    return jdbc.sql(
            "SELECT p.id, p.updated_at FROM ledger.payment_intents p"
                + " WHERE p.ledger_id = :ledgerId AND p.status = 'FAILED'"
                + "   AND p.fence_state = 'PENDING' AND p.updated_at < :before"
                + " ORDER BY p.updated_at, p.id LIMIT :limit")
        .param("ledgerId", ledgerId.value())
        .param("before", PaymentRepository.sql(before))
        .param("limit", limit)
        .query((rs, n) ->
            new ConsistencyIssue(
                "FENCE_NOT_CONFIRMED",
                Map.of(
                    "paymentId", rs.getString("id"),
                    "since", PaymentRepository.instant(rs, "updated_at").toString())))
        .list();
  }

  private List<ConsistencyIssue> subjectIssues(String sql, LedgerId ledgerId, int limit) {
    return jdbc.sql(sql)
        .param("ledgerId", ledgerId.value())
        .param("limit", limit)
        .query((rs, n) ->
            new ConsistencyIssue(
                rs.getString("reason"),
                Map.of(rs.getString("subject_type"), rs.getString("subject_id"))))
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
