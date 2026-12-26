package com.ledgerline.payouts.persistence;

import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payouts.domain.Movement;
import com.ledgerline.payouts.domain.PayableItem;
import com.ledgerline.payouts.domain.Payout;
import com.ledgerline.payouts.domain.PayoutCursor;
import com.ledgerline.payouts.domain.PayoutFilter;
import com.ledgerline.payouts.domain.PayoutItem;
import com.ledgerline.payouts.domain.PayoutStatus;
import com.ledgerline.payouts.domain.ReturnReason;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.time.LocalDate;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** Payouts, their items and their events. */
@Repository
public class PayoutRepository {

  private static final String COLUMNS =
      "id, ledger_id, merchant_id, currency, payout_date, expected_arrival_date, status,"
          + " amount_minor, item_count, destination_token, destination_last4,"
          + " payout_transaction_id, reversal_transaction_id, payout_file_id, return_reason,"
          + " created_at, submitted_at, paid_at, returned_at, canceled_at";

  private final JdbcClient jdbc;

  PayoutRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /** A new payout, before it is written. */
  public record NewPayout(
      UUID id,
      UUID ledgerId,
      UUID merchantId,
      CurrencyCode currency,
      LocalDate payoutDate,
      LocalDate expectedArrivalDate,
      long amountMinor,
      int itemCount,
      String destinationToken,
      String destinationLast4,
      UUID payoutTransactionId,
      PrincipalId createdBy,
      Instant createdAt) {}

  public void insert(NewPayout p) {
    jdbc.sql(
            "INSERT INTO ledger.payouts (id, ledger_id, merchant_id, currency, payout_date,"
                + " expected_arrival_date, status, amount_minor, item_count, destination_token,"
                + " destination_last4, payout_transaction_id, created_by_api_key_id, created_at)"
                + " VALUES (:id, :ledger, :merchant, :currency, :date, :arrival, 'CREATED',"
                + " :amount, :count, :token, :last4, :txn, :principal, :at)")
        .param("id", p.id())
        .param("ledger", p.ledgerId())
        .param("merchant", p.merchantId())
        .param("currency", p.currency().value())
        .param("date", p.payoutDate())
        .param("arrival", p.expectedArrivalDate())
        .param("amount", p.amountMinor())
        .param("count", p.itemCount())
        .param("token", p.destinationToken())
        .param("last4", p.destinationLast4())
        .param("txn", p.payoutTransactionId())
        .param("principal", p.createdBy().value())
        .param("at", utc(p.createdAt()))
        .update();
  }

  public void insertItems(UUID payoutId, List<PayableItem> items) {
    for (PayableItem item : items) {
      jdbc.sql(
              "INSERT INTO ledger.payout_items (id, payout_id, source_transaction_id, movement,"
                  + " merchant_amount_minor, active)"
                  + " VALUES (:id, :payout, :source, :movement, :amount, true)")
          .param("id", UUID.randomUUID())
          .param("payout", payoutId)
          .param("source", item.sourceTransactionId())
          .param("movement", item.movement().name())
          .param("amount", item.merchantAmountMinor())
          .update();
    }
  }

  public Optional<Payout> find(UUID id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.payouts WHERE id = :id")
        .param("id", id)
        .query(PayoutRepository::map)
        .optional();
  }

  /** The payout, its row locked until the caller's transaction ends. */
  public Optional<Payout> lock(UUID id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.payouts WHERE id = :id FOR UPDATE")
        .param("id", id)
        .query(PayoutRepository::map)
        .optional();
  }

  /** Whether the merchant has a CREATED, SUBMITTED or PAID payout for the date. */
  public boolean liveExists(UUID merchantId, LocalDate payoutDate) {
    return jdbc.sql(
            "SELECT EXISTS (SELECT 1 FROM ledger.payouts WHERE merchant_id = :m"
                + " AND payout_date = :d AND status IN ('CREATED', 'SUBMITTED', 'PAID'))")
        .param("m", merchantId)
        .param("d", payoutDate)
        .query(Boolean.class)
        .single();
  }

  /**
   * The CREATED payouts of a ledger, currency and date, locked in id order. A payout canceled while
   * this waits for its lock no longer matches when the lock is granted and is left out.
   */
  public List<Payout> lockCreated(UUID ledgerId, CurrencyCode currency, LocalDate payoutDate) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.payouts WHERE ledger_id = :ledger AND currency = :currency"
                + " AND payout_date = :date AND status = 'CREATED' ORDER BY id FOR UPDATE")
        .param("ledger", ledgerId)
        .param("currency", currency.value())
        .param("date", payoutDate)
        .query(PayoutRepository::map)
        .list();
  }

  /** How many CREATED payouts a ledger, currency and date has. */
  public long countCreated(UUID ledgerId, CurrencyCode currency, LocalDate payoutDate) {
    return jdbc.sql(
            "SELECT count(*) FROM ledger.payouts WHERE ledger_id = :ledger"
                + " AND currency = :currency AND payout_date = :date AND status = 'CREATED'")
        .param("ledger", ledgerId)
        .param("currency", currency.value())
        .param("date", payoutDate)
        .query(Long.class)
        .single();
  }

  public List<Payout> list(
      UUID ledgerId, PayoutFilter filter, Optional<PayoutCursor> after, int limit) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.payouts WHERE ledger_id = :ledger"
                + " AND (CAST(:merchant AS uuid) IS NULL OR merchant_id = :merchant)"
                + " AND (CAST(:status AS text) IS NULL OR status = :status)"
                + " AND (CAST(:from AS date) IS NULL OR payout_date >= :from)"
                + " AND (CAST(:to AS date) IS NULL OR payout_date <= :to)"
                + " AND (CAST(:afterDate AS date) IS NULL"
                + "      OR (payout_date, id) > (CAST(:afterDate AS date), CAST(:afterId AS uuid)))"
                + " ORDER BY payout_date, id LIMIT :limit")
        .param("ledger", ledgerId)
        .param("merchant", filter.merchantId())
        .param("status", filter.status() == null ? null : filter.status().name())
        .param("from", filter.from())
        .param("to", filter.to())
        .param("afterDate", after.map(PayoutCursor::payoutDate).orElse(null))
        .param("afterId", after.map(PayoutCursor::id).orElse(null))
        .param("limit", limit)
        .query(PayoutRepository::map)
        .list();
  }

  public List<PayoutItem> items(UUID payoutId, Optional<UUID> after, int limit) {
    return jdbc.sql(
            "SELECT id, payout_id, source_transaction_id, movement, merchant_amount_minor, active"
                + " FROM ledger.payout_items WHERE payout_id = :payout"
                + " AND (CAST(:after AS uuid) IS NULL OR id > :after)"
                + " ORDER BY id LIMIT :limit")
        .param("payout", payoutId)
        .param("after", after.orElse(null))
        .param("limit", limit)
        .query((rs, row) ->
            new PayoutItem(
                rs.getObject("id", UUID.class),
                rs.getObject("payout_id", UUID.class),
                rs.getObject("source_transaction_id", UUID.class),
                Movement.valueOf(rs.getString("movement")),
                rs.getLong("merchant_amount_minor"),
                rs.getBoolean("active")))
        .list();
  }

  public List<Payout> ofFile(UUID fileId) {
    return jdbc.sql(
            "SELECT " + COLUMNS + " FROM ledger.payouts WHERE payout_file_id = :file ORDER BY id")
        .param("file", fileId)
        .query(PayoutRepository::map)
        .list();
  }

  public void submit(List<UUID> payoutIds, UUID fileId, Instant at) {
    jdbc.sql(
            "UPDATE ledger.payouts SET status = 'SUBMITTED', payout_file_id = :file,"
                + " submitted_at = :at WHERE id = ANY (:ids) AND status = 'CREATED'")
        .param("file", fileId)
        .param("at", utc(at))
        .param("ids", payoutIds.toArray(UUID[]::new))
        .update();
  }

  public void markPaid(UUID id, PrincipalId principal, Instant at) {
    jdbc.sql(
            "UPDATE ledger.payouts SET status = 'PAID', paid_at = :at,"
                + " outcome_by_api_key_id = :principal WHERE id = :id")
        .param("id", id)
        .param("at", utc(at))
        .param("principal", principal.value())
        .update();
  }

  public void markReturned(
      UUID id, ReturnReason reason, UUID reversalTransactionId, PrincipalId principal, Instant at) {
    jdbc.sql(
            "UPDATE ledger.payouts SET status = 'RETURNED', returned_at = :at,"
                + " return_reason = :reason, reversal_transaction_id = :reversal,"
                + " outcome_by_api_key_id = :principal WHERE id = :id")
        .param("id", id)
        .param("at", utc(at))
        .param("reason", reason.name())
        .param("reversal", reversalTransactionId)
        .param("principal", principal.value())
        .update();
  }

  public void markCanceled(UUID id, UUID reversalTransactionId, PrincipalId principal, Instant at) {
    jdbc.sql(
            "UPDATE ledger.payouts SET status = 'CANCELED', canceled_at = :at,"
                + " reversal_transaction_id = :reversal, outcome_by_api_key_id = :principal"
                + " WHERE id = :id")
        .param("id", id)
        .param("at", utc(at))
        .param("reversal", reversalTransactionId)
        .param("principal", principal.value())
        .update();
  }

  /** Releases the payout's items, so a later payout can pay their source transactions again. */
  public int releaseItems(UUID payoutId, Instant at) {
    return jdbc.sql(
            "UPDATE ledger.payout_items SET active = false, deactivated_at = :at"
                + " WHERE payout_id = :payout AND active")
        .param("payout", payoutId)
        .param("at", utc(at))
        .update();
  }

  public UUID insertEvent(
      UUID payoutId, UUID ledgerId, UUID merchantId, PayoutStatus status, Instant occurredAt) {
    UUID id = UUID.randomUUID();
    jdbc.sql(
            "INSERT INTO ledger.payout_events (id, payout_id, ledger_id, merchant_id, status,"
                + " occurred_at) VALUES (:id, :payout, :ledger, :merchant, :status, :at)")
        .param("id", id)
        .param("payout", payoutId)
        .param("ledger", ledgerId)
        .param("merchant", merchantId)
        .param("status", status.name())
        .param("at", utc(occurredAt))
        .update();
    return id;
  }

  /** The sum of CREATED and SUBMITTED payouts of a merchant: what is on its way. */
  public long inTransitMinor(UUID merchantId) {
    return jdbc.sql(
            "SELECT coalesce(sum(amount_minor), 0) FROM ledger.payouts"
                + " WHERE merchant_id = :m AND status IN ('CREATED', 'SUBMITTED')")
        .param("m", merchantId)
        .query(Long.class)
        .single();
  }

  /** How many payouts have been SUBMITTED since before {@code before}. */
  public long submittedBefore(Instant before) {
    return jdbc.sql(
            "SELECT count(*) FROM ledger.payouts WHERE status = 'SUBMITTED' AND submitted_at < :b")
        .param("b", utc(before))
        .query(Long.class)
        .single();
  }

  /** The SUBMITTED payouts of a ledger submitted before {@code before}, oldest first. */
  public List<Payout> submittedBefore(UUID ledgerId, Instant before, int limit) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.payouts WHERE ledger_id = :ledger AND status = 'SUBMITTED'"
                + " AND submitted_at < :b ORDER BY submitted_at, id LIMIT :limit")
        .param("ledger", ledgerId)
        .param("b", utc(before))
        .param("limit", limit)
        .query(PayoutRepository::map)
        .list();
  }

  static Payout map(ResultSet rs, int row) throws SQLException {
    String reason = rs.getString("return_reason");
    return new Payout(
        rs.getObject("id", UUID.class),
        rs.getObject("ledger_id", UUID.class),
        rs.getObject("merchant_id", UUID.class),
        CurrencyCode.of(rs.getString("currency")),
        rs.getObject("payout_date", LocalDate.class),
        rs.getObject("expected_arrival_date", LocalDate.class),
        PayoutStatus.valueOf(rs.getString("status")),
        rs.getLong("amount_minor"),
        rs.getInt("item_count"),
        rs.getString("destination_token"),
        rs.getString("destination_last4"),
        rs.getObject("payout_transaction_id", UUID.class),
        Optional.ofNullable(rs.getObject("reversal_transaction_id", UUID.class)),
        Optional.ofNullable(rs.getObject("payout_file_id", UUID.class)),
        Optional.ofNullable(reason).map(ReturnReason::valueOf),
        rs.getObject("created_at", OffsetDateTime.class).toInstant(),
        instant(rs, "submitted_at"),
        instant(rs, "paid_at"),
        instant(rs, "returned_at"),
        instant(rs, "canceled_at"));
  }

  private static Optional<Instant> instant(ResultSet rs, String column) throws SQLException {
    return Optional.ofNullable(rs.getObject(column, OffsetDateTime.class))
        .map(OffsetDateTime::toInstant);
  }

  static OffsetDateTime utc(Instant instant) {
    return OffsetDateTime.ofInstant(instant, ZoneOffset.UTC);
  }

  /**
   * Runs the payout checks deferred to commit now, so that a rejection surfaces here, and defers
   * them again, so that a later change in the same transaction is checked once it is complete.
   */
  public void checkConstraints() {
    jdbc.sql("SET CONSTRAINTS " + PAYOUT_CONSTRAINTS + " IMMEDIATE").update();
    jdbc.sql("SET CONSTRAINTS " + PAYOUT_CONSTRAINTS + " DEFERRED").update();
  }

  private static final String PAYOUT_CONSTRAINTS =
      "ledger.payouts_consistent, ledger.payout_items_consistent,"
          + " ledger.payout_events_consistent, ledger.payouts_funded";
}
