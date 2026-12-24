package com.ledgerline.activity;

import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
class MerchantActivityRepository {

  static final String PROJECTION = "merchant-activity";

  record State(int activeVersion, Optional<Integer> buildingVersion) {}

  record Rebuild(
      UUID id, int version, String status, Instant startedAt, Optional<Instant> finishedAt) {}

  record Latest(
      UUID paymentId, long version, String status, Long captured, Long fee, long refunded) {}

  private final JdbcClient jdbc;

  MerchantActivityRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  void insert(int projectionVersion, ActivityItem i) {
    jdbc.sql(
            "INSERT INTO ledger.merchant_activity (projection_version, event_id, merchant_id,"
                + " ledger_id, payment_id, aggregate_version, event_type, refund_id, refund_status,"
                + " from_status, status, cause, method, amount_minor, captured_amount_minor,"
                + " fee_minor, refund_amount_minor, refunded_minor, currency, occurred_at)"
                + " VALUES (:pv, :eventId, :merchant, :ledger, :payment, :version, :type, :refund,"
                + " :refundStatus, :from, :status, :cause, :method, :amount, :captured, :fee,"
                + " :refundAmount, :refunded, :currency, :occurredAt)")
        .param("pv", projectionVersion)
        .param("eventId", i.eventId())
        .param("merchant", i.merchantId())
        .param("ledger", i.ledgerId())
        .param("payment", i.paymentId())
        .param("version", i.aggregateVersion())
        .param("type", i.eventType())
        .param("refund", i.refundId().orElse(null))
        .param("refundStatus", i.refundStatus().orElse(null))
        .param("from", i.fromStatus().orElse(null))
        .param("status", i.status())
        .param("cause", i.cause())
        .param("method", i.method())
        .param("amount", i.amountMinor())
        .param("captured", i.capturedAmountMinor().orElse(null))
        .param("fee", i.feeMinor().orElse(null))
        .param("refundAmount", i.refundAmountMinor().orElse(null))
        .param("refunded", i.refundedMinor())
        .param("currency", i.currency())
        .param("occurredAt", i.occurredAt().atOffset(ZoneOffset.UTC))
        .update();
  }

  List<ActivityItem> page(UUID merchantId, Optional<ActivityCursor> after, int limit) {
    ActivityCursor c = after.orElse(null);
    return jdbc.sql(
            "SELECT a.* FROM ledger.merchant_activity a"
                + " JOIN ledger.projection_state s ON s.projection_name = :name"
                + "   AND a.projection_version = s.active_version"
                + " WHERE a.merchant_id = :merchant AND (CAST(:afterAt AS timestamptz) IS NULL"
                + "   OR (a.occurred_at, a.payment_id, a.aggregate_version)"
                + "     > (:afterAt, :afterPayment, :afterVersion))"
                + " ORDER BY a.occurred_at, a.payment_id, a.aggregate_version LIMIT :limit")
        .param("name", PROJECTION)
        .param("merchant", merchantId)
        .param("afterAt", c == null ? null : c.occurredAt().atOffset(ZoneOffset.UTC))
        .param("afterPayment", c == null ? new UUID(0, 0) : c.paymentId())
        .param("afterVersion", c == null ? 0L : c.aggregateVersion())
        .param("limit", limit)
        .query(MerchantActivityRepository::map)
        .list();
  }

  State state() {
    return jdbc.sql(
            "SELECT active_version, building_version FROM ledger.projection_state"
                + " WHERE projection_name = :name")
        .param("name", PROJECTION)
        .query((rs, n) ->
            new State(
                rs.getInt("active_version"),
                Optional.ofNullable(rs.getObject("building_version", Integer.class))))
        .single();
  }

  State lockState() {
    return jdbc.sql(
            "SELECT active_version, building_version FROM ledger.projection_state"
                + " WHERE projection_name = :name FOR UPDATE")
        .param("name", PROJECTION)
        .query((rs, n) ->
            new State(
                rs.getInt("active_version"),
                Optional.ofNullable(rs.getObject("building_version", Integer.class))))
        .single();
  }

  int nextVersion() {
    return jdbc.sql(
            "SELECT greatest(s.active_version, coalesce(max(r.projection_version), 0)) + 1"
                + " FROM ledger.projection_state s LEFT JOIN ledger.projection_rebuilds r"
                + " ON r.projection_name = s.projection_name WHERE s.projection_name = :name"
                + " GROUP BY s.active_version")
        .param("name", PROJECTION)
        .query(Integer.class)
        .single();
  }

  void startBuilding(UUID rebuildId, int version, UUID principal) {
    jdbc.sql(
            "INSERT INTO ledger.projection_rebuilds (id, projection_name, projection_version,"
                + " status, requested_by_api_key_id) VALUES (:id, :name, :version, 'BUILDING',"
                + " :principal)")
        .param("id", rebuildId)
        .param("name", PROJECTION)
        .param("version", version)
        .param("principal", principal)
        .update();
    jdbc.sql(
            "UPDATE ledger.projection_state SET building_version = :version, updated_at = now()"
                + " WHERE projection_name = :name")
        .param("name", PROJECTION)
        .param("version", version)
        .update();
  }

  void switchTo(int version) {
    jdbc.sql(
            "UPDATE ledger.projection_state SET active_version = :version,"
                + " building_version = NULL, updated_at = now() WHERE projection_name = :name")
        .param("name", PROJECTION)
        .param("version", version)
        .update();
    jdbc.sql(
            "UPDATE ledger.projection_rebuilds SET status = 'SWITCHED', finished_at = now()"
                + " WHERE projection_name = :name AND projection_version = :version"
                + " AND status = 'BUILDING'")
        .param("name", PROJECTION)
        .param("version", version)
        .update();
  }

  Optional<Rebuild> rebuild(UUID id) {
    return jdbc.sql(
            "SELECT id, projection_version, status, started_at, finished_at"
                + " FROM ledger.projection_rebuilds WHERE id = :id")
        .param("id", id)
        .query((rs, n) ->
            new Rebuild(
                rs.getObject("id", UUID.class),
                rs.getInt("projection_version"),
                rs.getString("status"),
                rs.getObject("started_at", OffsetDateTime.class).toInstant(),
                Optional.ofNullable(rs.getObject("finished_at", OffsetDateTime.class))
                    .map(OffsetDateTime::toInstant)))
        .optional();
  }

  /** Deletes up to {@code limit} rows of an inactive projection version. */
  int deleteVersion(int version, int limit) {
    return jdbc.sql(
            "DELETE FROM ledger.merchant_activity WHERE ctid IN (SELECT ctid FROM"
                + " ledger.merchant_activity WHERE projection_version = :pv LIMIT :limit)")
        .param("pv", version)
        .param("limit", limit)
        .update();
  }

  /** The latest projected event of each payment of the active version, optionally of a merchant. */
  List<Latest> latestPerPayment(Optional<UUID> merchantId) {
    return jdbc.sql(
            "SELECT DISTINCT ON (a.payment_id) a.payment_id, a.aggregate_version, a.status,"
                + " a.captured_amount_minor, a.fee_minor, a.refunded_minor"
                + " FROM ledger.merchant_activity a JOIN ledger.projection_state s"
                + "   ON s.projection_name = :name AND a.projection_version = s.active_version"
                + " WHERE CAST(:merchant AS uuid) IS NULL OR a.merchant_id = :merchant"
                + " ORDER BY a.payment_id, a.aggregate_version DESC")
        .param("name", PROJECTION)
        .param("merchant", merchantId.orElse(null))
        .query((rs, n) ->
            new Latest(
                rs.getObject("payment_id", UUID.class),
                rs.getLong("aggregate_version"),
                rs.getString("status"),
                rs.getObject("captured_amount_minor", Long.class),
                rs.getObject("fee_minor", Long.class),
                rs.getLong("refunded_minor")))
        .list();
  }

  private static ActivityItem map(ResultSet rs, int n) throws SQLException {
    return new ActivityItem(
        rs.getObject("event_id", UUID.class),
        rs.getObject("merchant_id", UUID.class),
        rs.getObject("ledger_id", UUID.class),
        rs.getObject("payment_id", UUID.class),
        rs.getLong("aggregate_version"),
        rs.getString("event_type"),
        Optional.ofNullable(rs.getObject("refund_id", UUID.class)),
        Optional.ofNullable(rs.getString("refund_status")),
        Optional.ofNullable(rs.getString("from_status")),
        rs.getString("status"),
        rs.getString("cause"),
        rs.getString("method"),
        rs.getLong("amount_minor"),
        Optional.ofNullable(rs.getObject("captured_amount_minor", Long.class)),
        Optional.ofNullable(rs.getObject("fee_minor", Long.class)),
        Optional.ofNullable(rs.getObject("refund_amount_minor", Long.class)),
        rs.getLong("refunded_minor"),
        rs.getString("currency"),
        rs.getObject("occurred_at", OffsetDateTime.class).toInstant());
  }
}
