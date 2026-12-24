package com.ledgerline.payments.persistence;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.payments.domain.PaymentId;
import com.ledgerline.payments.domain.Refund;
import com.ledgerline.payments.domain.RefundId;
import com.ledgerline.payments.domain.RefundStatus;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * Refunds of payments. Rows are changed only while their payment's row is locked, so the payment
 * lock orders every change to a payment's refunds.
 */
@Repository
public class RefundRepository {

  private static final String COLUMNS =
      "id, payment_id, ledger_id, amount_minor, reason, status, refund_transaction_id,"
          + " next_resolution_at, created_by_api_key_id, created_at, completed_at";

  private final JdbcClient jdbc;

  RefundRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** Inserts a new refund in status PROCESSING. */
  public void insert(Refund r) {
    jdbc.sql(
            "INSERT INTO ledger.payment_refunds (id, payment_id, ledger_id, amount_minor, reason,"
                + " status, created_by_api_key_id, created_at, updated_at)"
                + " VALUES (:id, :paymentId, :ledgerId, :amount, :reason, 'PROCESSING',"
                + " :createdBy, :createdAt, :createdAt)")
        .param("id", r.id().value())
        .param("paymentId", r.paymentId().value())
        .param("ledgerId", r.ledgerId().value())
        .param("amount", r.amountMinor())
        .param("reason", r.reason())
        .param("createdBy", r.createdBy().value())
        .param("createdAt", sql(r.createdAt()))
        .update();
  }

  /** Writes the mutable columns of {@code r}. */
  public void update(Refund r) {
    jdbc.sql(
            "UPDATE ledger.payment_refunds SET status = :status,"
                + " refund_transaction_id = :transaction, next_resolution_at = :next,"
                + " completed_at = :completedAt, updated_at = now() WHERE id = :id")
        .param("status", r.status().name())
        .param("transaction", r.refundTransactionId().map(TransactionId::value).orElse(null))
        .param("next", r.nextResolutionAt().map(RefundRepository::sql).orElse(null))
        .param("completedAt", r.completedAt().map(RefundRepository::sql).orElse(null))
        .param("id", r.id().value())
        .update();
  }

  public Optional<Refund> find(RefundId id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.payment_refunds WHERE id = :id")
        .param("id", id.value())
        .query(RefundRepository::map)
        .optional();
  }

  public List<Refund> forPayment(PaymentId paymentId) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.payment_refunds WHERE payment_id = :paymentId"
                + " ORDER BY created_at, id")
        .param("paymentId", paymentId.value())
        .query(RefundRepository::map)
        .list();
  }

  /**
   * Leases up to {@code limit} refunds whose outcome is unknown and whose next resolution time has
   * come, moving that time to {@code leaseUntil} so that concurrent resolvers skip them.
   */
  public List<RefundId> leaseUnknown(Instant now, Instant leaseUntil, int limit) {
    return jdbc.sql(
            "UPDATE ledger.payment_refunds SET next_resolution_at = :leaseUntil, updated_at = now()"
                + " WHERE id IN (SELECT id FROM ledger.payment_refunds"
                + "   WHERE status = 'UNKNOWN' AND next_resolution_at <= :now"
                + "   ORDER BY next_resolution_at LIMIT :limit FOR UPDATE SKIP LOCKED)"
                + " RETURNING id")
        .param("leaseUntil", sql(leaseUntil))
        .param("now", sql(now))
        .param("limit", limit)
        .query((rs, n) -> RefundId.of(rs.getObject("id", UUID.class)))
        .list();
  }

  /** The number of refunds whose outcome is unknown. */
  public long unknownCount() {
    return jdbc.sql("SELECT count(*) FROM ledger.payment_refunds WHERE status = 'UNKNOWN'")
        .query(Long.class)
        .single();
  }

  private static Refund map(ResultSet rs, int rowNum) throws SQLException {
    UUID transaction = rs.getObject("refund_transaction_id", UUID.class);
    return new Refund(
        RefundId.of(rs.getObject("id", UUID.class)),
        PaymentId.of(rs.getObject("payment_id", UUID.class)),
        LedgerId.of(rs.getObject("ledger_id", UUID.class)),
        rs.getLong("amount_minor"),
        rs.getString("reason"),
        RefundStatus.valueOf(rs.getString("status")),
        Optional.ofNullable(transaction).map(TransactionId::of),
        Optional.ofNullable(instant(rs, "next_resolution_at")),
        PrincipalId.of(rs.getObject("created_by_api_key_id", UUID.class)),
        instant(rs, "created_at"),
        Optional.ofNullable(instant(rs, "completed_at")));
  }

  private static Instant instant(ResultSet rs, String column) throws SQLException {
    return PaymentRepository.instant(rs, column);
  }

  private static OffsetDateTime sql(Instant instant) {
    return PaymentRepository.sql(instant);
  }
}
