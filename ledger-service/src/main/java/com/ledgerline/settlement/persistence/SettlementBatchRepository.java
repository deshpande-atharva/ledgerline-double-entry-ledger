package com.ledgerline.settlement.persistence;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.settlement.domain.SettleableItem;
import com.ledgerline.settlement.domain.SettlementBatch;
import com.ledgerline.settlement.domain.SettlementBatchStatus;
import com.ledgerline.settlement.domain.SettlementItem;
import com.ledgerline.settlement.domain.SettlementItemKind;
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

/** Settlement batches and their items, and the captures and refunds waiting to be settled. */
@Repository
public class SettlementBatchRepository {

  private static final String BATCH_COLUMNS =
      "b.id, b.integration_id, i.code AS integration_code, b.ledger_id, b.processor_id,"
          + " b.currency, b.settlement_date, b.status, b.gross_minor, b.fee_minor, b.net_minor,"
          + " b.item_count, b.settlement_transaction_id, b.closed_by_api_key_id, b.created_at,"
          + " b.closed_at";

  private static final String BATCHES =
      " FROM ledger.settlement_batches b"
          + " JOIN ledger.processor_integrations_view i ON i.id = b.integration_id";

  private static final String ITEM_COLUMNS =
      "id, batch_id, kind, coalesce(payment_id, refund_id) AS source_id, source_transaction_id,"
          + " gross_minor, processor_fee_minor, net_minor, captured_or_refunded_at, late,"
          + " created_at";

  /** The natural key of a batch. */
  public record BatchKey(
      UUID integrationId, LedgerId ledgerId, CurrencyCode currency, LocalDate settlementDate) {}

  /** The sums of a batch's items, and how many of them are late. */
  public record ItemSums(long grossMinor, long feeMinor, int itemCount, int lateCount) {}

  private final JdbcClient jdbc;

  SettlementBatchRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /**
   * The captures and refunds of {@code processorId} recorded before {@code before} that are in no
   * batch yet, after {@code (afterAt, afterTransaction)} in (recorded, transaction) order. Only
   * card payments have a processor, so wallet payments never appear.
   */
  public List<SettleableItem> settleable(
      UUID processorId,
      Instant before,
      Optional<Instant> afterAt,
      Optional<UUID> afterTransaction,
      int limit) {
    return jdbc.sql(
            "SELECT * FROM ("
                + " SELECT 'CAPTURE' AS kind, p.id AS source_id, p.capture_transaction_id AS txn,"
                + "   p.captured_amount_minor AS gross, t.effective_at"
                + " FROM ledger.payment_intents_view p"
                + " JOIN ledger.ledger_transactions_view t ON t.id = p.capture_transaction_id"
                + " WHERE p.processor_id = :processor AND p.method = 'CARD'"
                + "   AND t.status = 'POSTED' AND t.effective_at < :before"
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.settlement_items s"
                + "                   WHERE s.source_transaction_id = p.capture_transaction_id)"
                + " UNION ALL"
                + " SELECT 'REFUND', r.id, r.refund_transaction_id, -r.amount_minor, t.effective_at"
                + " FROM ledger.payment_refunds_view r"
                + " JOIN ledger.payment_intents_view p ON p.id = r.payment_id"
                + " JOIN ledger.ledger_transactions_view t ON t.id = r.refund_transaction_id"
                + " WHERE p.processor_id = :processor AND p.method = 'CARD'"
                + "   AND r.status = 'SUCCEEDED' AND t.status = 'POSTED'"
                + "   AND t.effective_at < :before"
                + "   AND NOT EXISTS (SELECT 1 FROM ledger.settlement_items s"
                + "                   WHERE s.source_transaction_id = r.refund_transaction_id)"
                + ") eligible"
                + " WHERE CAST(:afterAt AS timestamptz) IS NULL"
                + "   OR (effective_at, txn) > (CAST(:afterAt AS timestamptz), CAST(:afterTxn AS uuid))"
                + " ORDER BY effective_at, txn LIMIT :limit")
        .param("processor", processorId)
        .param("before", utc(before))
        .param("afterAt", afterAt.map(SettlementBatchRepository::utc).orElse(null))
        .param("afterTxn", afterTransaction.orElse(null))
        .param("limit", limit)
        .query((rs, row) ->
            new SettleableItem(
                SettlementItemKind.valueOf(rs.getString("kind")),
                rs.getObject("source_id", UUID.class),
                rs.getObject("txn", UUID.class),
                rs.getLong("gross"),
                instant(rs, "effective_at")))
        .list();
  }

  /** The number of settleable items of {@code processorId} recorded before {@code before}. */
  public long countSettleable(UUID processorId, Instant before) {
    return jdbc.sql(
            "SELECT"
                + " (SELECT count(*) FROM ledger.payment_intents_view p"
                + "  JOIN ledger.ledger_transactions_view t ON t.id = p.capture_transaction_id"
                + "  WHERE p.processor_id = :processor AND p.method = 'CARD'"
                + "    AND t.effective_at < :before"
                + "    AND NOT EXISTS (SELECT 1 FROM ledger.settlement_items s"
                + "                    WHERE s.source_transaction_id = p.capture_transaction_id))"
                + " + (SELECT count(*) FROM ledger.payment_refunds_view r"
                + "  JOIN ledger.payment_intents_view p ON p.id = r.payment_id"
                + "  JOIN ledger.ledger_transactions_view t ON t.id = r.refund_transaction_id"
                + "  WHERE p.processor_id = :processor AND p.method = 'CARD'"
                + "    AND r.status = 'SUCCEEDED' AND t.effective_at < :before"
                + "    AND NOT EXISTS (SELECT 1 FROM ledger.settlement_items s"
                + "                    WHERE s.source_transaction_id = r.refund_transaction_id))")
        .param("processor", processorId)
        .param("before", utc(before))
        .query(Long.class)
        .single();
  }

  /** The batch with this key, created OPEN if absent. */
  public SettlementBatch openOrGet(BatchKey key, UUID processorId) {
    jdbc.sql(
            "INSERT INTO ledger.settlement_batches (id, integration_id, ledger_id, processor_id,"
                + " currency, settlement_date, status)"
                + " VALUES (:id, :integration, :ledger, :processor, :currency, :date, 'OPEN')"
                + " ON CONFLICT (integration_id, ledger_id, currency, settlement_date) DO NOTHING")
        .param("id", UUID.randomUUID())
        .param("integration", key.integrationId())
        .param("ledger", key.ledgerId().value())
        .param("processor", processorId)
        .param("currency", key.currency().value())
        .param("date", key.settlementDate())
        .update();
    return find(key).orElseThrow();
  }

  public Optional<SettlementBatch> find(BatchKey key) {
    return jdbc.sql(
            "SELECT "
                + BATCH_COLUMNS
                + BATCHES
                + " WHERE b.integration_id = :integration AND b.ledger_id = :ledger"
                + " AND b.currency = :currency AND b.settlement_date = :date")
        .param("integration", key.integrationId())
        .param("ledger", key.ledgerId().value())
        .param("currency", key.currency().value())
        .param("date", key.settlementDate())
        .query(SettlementBatchRepository::batch)
        .optional();
  }

  /** The batch with this key, locked FOR UPDATE until the caller's transaction ends. */
  public Optional<SettlementBatch> lockForClose(BatchKey key) {
    Optional<UUID> id =
        jdbc.sql(
                "SELECT id FROM ledger.settlement_batches"
                    + " WHERE integration_id = :integration AND ledger_id = :ledger"
                    + " AND currency = :currency AND settlement_date = :date FOR UPDATE")
            .param("integration", key.integrationId())
            .param("ledger", key.ledgerId().value())
            .param("currency", key.currency().value())
            .param("date", key.settlementDate())
            .query(UUID.class)
            .optional();
    return id.flatMap(this::find);
  }

  public Optional<SettlementBatch> find(UUID id) {
    return jdbc.sql("SELECT " + BATCH_COLUMNS + BATCHES + " WHERE b.id = :id")
        .param("id", id)
        .query(SettlementBatchRepository::batch)
        .optional();
  }

  /**
   * Inserts the items into the batch; an item whose source transaction is already in a batch is
   * skipped. Returns the number inserted.
   */
  public int insertItems(UUID batchId, List<SettlementItem> items) {
    int inserted = 0;
    for (SettlementItem item : items) {
      boolean capture = item.kind() == SettlementItemKind.CAPTURE;
      inserted +=
          jdbc.sql(
                  "INSERT INTO ledger.settlement_items (id, batch_id, payment_id, refund_id,"
                      + " source_transaction_id, kind, gross_minor, processor_fee_minor,"
                      + " net_minor, captured_or_refunded_at, late)"
                      + " VALUES (:id, :batch, :payment, :refund, :txn, :kind, :gross, :fee,"
                      + " :net, :at, :late)"
                      + " ON CONFLICT (source_transaction_id) DO NOTHING")
              .param("id", item.id())
              .param("batch", batchId)
              .param("payment", capture ? item.sourceId() : null)
              .param("refund", capture ? null : item.sourceId())
              .param("txn", item.sourceTransactionId())
              .param("kind", item.kind().name())
              .param("gross", item.grossMinor())
              .param("fee", item.processorFeeMinor())
              .param("net", item.netMinor())
              .param("at", utc(item.recordedAt()))
              .param("late", item.late())
              .update();
    }
    return inserted;
  }

  public ItemSums sums(UUID batchId) {
    return jdbc.sql(
            "SELECT coalesce(sum(gross_minor), 0) AS gross,"
                + " coalesce(sum(processor_fee_minor), 0) AS fee, count(*) AS items,"
                + " count(*) FILTER (WHERE late) AS late"
                + " FROM ledger.settlement_items WHERE batch_id = :batch")
        .param("batch", batchId)
        .query((rs, row) ->
            new ItemSums(
                rs.getLong("gross"), rs.getLong("fee"), rs.getInt("items"), rs.getInt("late")))
        .single();
  }

  public void markClosing(UUID batchId) {
    jdbc.sql("UPDATE ledger.settlement_batches SET status = 'CLOSING' WHERE id = :id")
        .param("id", batchId)
        .update();
  }

  public void markClosed(
      UUID batchId,
      ItemSums sums,
      Optional<TransactionId> transactionId,
      PrincipalId closedBy,
      Instant closedAt) {
    jdbc.sql(
            "UPDATE ledger.settlement_batches SET status = 'CLOSED', gross_minor = :gross,"
                + " fee_minor = :fee, net_minor = :net, item_count = :items,"
                + " settlement_transaction_id = :txn, closed_by_api_key_id = :by,"
                + " closed_at = :closedAt WHERE id = :id")
        .param("gross", sums.grossMinor())
        .param("fee", sums.feeMinor())
        .param("net", Math.subtractExact(sums.grossMinor(), sums.feeMinor()))
        .param("items", sums.itemCount())
        .param("txn", transactionId.map(TransactionId::value).orElse(null))
        .param("by", closedBy.value())
        .param("closedAt", utc(closedAt))
        .param("id", batchId)
        .update();
  }

  /** A page of a ledger's batches, latest settlement date first, optionally filtered. */
  public List<SettlementBatch> page(
      LedgerId ledgerId,
      Optional<String> integrationCode,
      Optional<CurrencyCode> currency,
      Optional<SettlementBatchStatus> status,
      Optional<LocalDate> from,
      Optional<LocalDate> to,
      Optional<LocalDate> afterDate,
      Optional<UUID> afterId,
      int limit) {
    return jdbc.sql(
            "SELECT "
                + BATCH_COLUMNS
                + BATCHES
                + " WHERE b.ledger_id = :ledger"
                + " AND (CAST(:integration AS text) IS NULL OR i.code = :integration)"
                + " AND (CAST(:currency AS text) IS NULL OR b.currency = :currency)"
                + " AND (CAST(:status AS text) IS NULL OR b.status = :status)"
                + " AND (CAST(:from AS date) IS NULL OR b.settlement_date >= :from)"
                + " AND (CAST(:to AS date) IS NULL OR b.settlement_date <= :to)"
                + " AND (CAST(:afterDate AS date) IS NULL"
                + "   OR (b.settlement_date, b.id) < (CAST(:afterDate AS date), CAST(:afterId AS uuid)))"
                + " ORDER BY b.settlement_date DESC, b.id DESC LIMIT :limit")
        .param("ledger", ledgerId.value())
        .param("integration", integrationCode.orElse(null))
        .param("currency", currency.map(CurrencyCode::value).orElse(null))
        .param("status", status.map(Enum::name).orElse(null))
        .param("from", from.orElse(null))
        .param("to", to.orElse(null))
        .param("afterDate", afterDate.orElse(null))
        .param("afterId", afterId.orElse(null))
        .param("limit", limit)
        .query(SettlementBatchRepository::batch)
        .list();
  }

  /** A page of a batch's items in id order. */
  public List<SettlementItem> items(UUID batchId, Optional<UUID> afterId, int limit) {
    return jdbc.sql(
            "SELECT "
                + ITEM_COLUMNS
                + " FROM ledger.settlement_items"
                + " WHERE batch_id = :batch"
                + " AND (CAST(:afterId AS uuid) IS NULL OR id > CAST(:afterId AS uuid))"
                + " ORDER BY id LIMIT :limit")
        .param("batch", batchId)
        .param("afterId", afterId.orElse(null))
        .param("limit", limit)
        .query(SettlementBatchRepository::item)
        .list();
  }

  private static SettlementBatch batch(ResultSet rs, int row) throws SQLException {
    SettlementBatchStatus status = SettlementBatchStatus.valueOf(rs.getString("status"));
    Optional<SettlementBatch.Totals> totals =
        status == SettlementBatchStatus.CLOSED
            ? Optional.of(
                new SettlementBatch.Totals(
                    rs.getLong("gross_minor"),
                    rs.getLong("fee_minor"),
                    rs.getLong("net_minor"),
                    rs.getInt("item_count")))
            : Optional.empty();
    UUID txn = rs.getObject("settlement_transaction_id", UUID.class);
    UUID closedBy = rs.getObject("closed_by_api_key_id", UUID.class);
    OffsetDateTime closedAt = rs.getObject("closed_at", OffsetDateTime.class);
    return new SettlementBatch(
        rs.getObject("id", UUID.class),
        rs.getObject("integration_id", UUID.class),
        rs.getString("integration_code"),
        LedgerId.of(rs.getObject("ledger_id", UUID.class)),
        rs.getObject("processor_id", UUID.class),
        CurrencyCode.of(rs.getString("currency")),
        rs.getObject("settlement_date", LocalDate.class),
        status,
        totals,
        Optional.ofNullable(txn).map(TransactionId::of),
        Optional.ofNullable(closedBy).map(PrincipalId::of),
        instant(rs, "created_at"),
        Optional.ofNullable(closedAt).map(OffsetDateTime::toInstant));
  }

  private static SettlementItem item(ResultSet rs, int row) throws SQLException {
    return new SettlementItem(
        rs.getObject("id", UUID.class),
        rs.getObject("batch_id", UUID.class),
        SettlementItemKind.valueOf(rs.getString("kind")),
        rs.getObject("source_id", UUID.class),
        rs.getObject("source_transaction_id", UUID.class),
        rs.getLong("gross_minor"),
        rs.getLong("processor_fee_minor"),
        rs.getLong("net_minor"),
        instant(rs, "captured_or_refunded_at"),
        rs.getBoolean("late"),
        instant(rs, "created_at"));
  }

  private static Instant instant(ResultSet rs, String column) throws SQLException {
    return rs.getObject(column, OffsetDateTime.class).toInstant();
  }

  private static OffsetDateTime utc(Instant instant) {
    return OffsetDateTime.ofInstant(instant, ZoneOffset.UTC);
  }
}
