package com.ledgerline.outbox;

import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.util.Collection;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
class OutboxRepository {

  record NewEvent(
      UUID id,
      AggregateType aggregate,
      UUID aggregateId,
      long version,
      UUID ledgerId,
      UUID sourceId,
      String eventType,
      String subject,
      String payloadJson) {}

  record PendingEvent(
      UUID id,
      long seq,
      String topic,
      String partitionKey,
      String eventType,
      String payloadJson,
      int publishAttempts) {}

  record Backlog(long count, Instant oldestCreatedAt) {}

  private final JdbcClient jdbc;

  OutboxRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  long nextVersion(AggregateType aggregate, UUID aggregateId) {
    return jdbc.sql(
            "SELECT coalesce(max(aggregate_version), 0) + 1 FROM ledger.outbox_events"
                + " WHERE aggregate_type = :type AND aggregate_id = :id")
        .param("type", aggregate.name())
        .param("id", aggregateId)
        .query(Long.class)
        .single();
  }

  void insert(NewEvent e) {
    jdbc.sql(
            "INSERT INTO ledger.outbox_events (id, aggregate_type, aggregate_id, aggregate_version,"
                + " ledger_id, source_table, source_id, topic, partition_key, event_type,"
                + " schema_subject, payload_json) VALUES (:id, :type, :aggregateId, :version,"
                + " :ledgerId, :sourceTable, :sourceId, :topic, :key, :eventType, :subject,"
                + " CAST(:payload AS jsonb))")
        .param("id", e.id())
        .param("type", e.aggregate().name())
        .param("aggregateId", e.aggregateId())
        .param("version", e.version())
        .param("ledgerId", e.ledgerId())
        .param("sourceTable", e.aggregate().sourceTable())
        .param("sourceId", e.sourceId())
        .param("topic", e.aggregate().topic())
        .param("key", e.aggregateId().toString())
        .param("eventType", e.eventType())
        .param("subject", e.subject())
        .param("payload", e.payloadJson())
        .update();
  }

  /** The oldest unpublished events in insertion order. */
  List<PendingEvent> unpublished(int limit) {
    return jdbc.sql(
            "SELECT id, seq, topic, partition_key, event_type, payload_json::text AS payload,"
                + " publish_attempts FROM ledger.outbox_events WHERE published_at IS NULL"
                + " ORDER BY seq LIMIT :limit")
        .param("limit", limit)
        .query(OutboxRepository::mapPending)
        .list();
  }

  int markPublished(List<UUID> ids) {
    if (ids.isEmpty()) {
      return 0;
    }
    return jdbc.sql(
            "UPDATE ledger.outbox_events SET published_at = clock_timestamp(),"
                + " publish_attempts = publish_attempts + 1, last_error = NULL"
                + " WHERE id IN (:ids) AND published_at IS NULL")
        .param("ids", ids)
        .update();
  }

  void recordFailure(UUID id, String error) {
    jdbc.sql(
            "UPDATE ledger.outbox_events SET publish_attempts = publish_attempts + 1,"
                + " last_error = :error WHERE id = :id AND published_at IS NULL")
        .param("id", id)
        .param("error", error.length() > 1000 ? error.substring(0, 1000) : error)
        .update();
  }

  Backlog backlog() {
    return jdbc.sql(
            "SELECT count(*) AS n, min(created_at) AS oldest FROM ledger.outbox_events"
                + " WHERE published_at IS NULL")
        .query((rs, n) -> {
          OffsetDateTime oldest = rs.getObject("oldest", OffsetDateTime.class);
          return new Backlog(rs.getLong("n"), oldest == null ? null : oldest.toInstant());
        })
        .single();
  }

  long publishedCount(String topic) {
    return jdbc.sql(
            "SELECT count(*) FROM ledger.outbox_events WHERE topic = :topic"
                + " AND published_at IS NOT NULL")
        .param("topic", topic)
        .query(Long.class)
        .single();
  }

  Map<UUID, Long> latestVersions(AggregateType type, Collection<UUID> ids) {
    Map<UUID, Long> versions = new HashMap<>();
    if (ids.isEmpty()) {
      return versions;
    }
    jdbc.sql(
            "SELECT aggregate_id, max(aggregate_version) AS version FROM ledger.outbox_events"
                + " WHERE aggregate_type = :type AND aggregate_id IN (:ids) GROUP BY aggregate_id")
        .param("type", type.name())
        .param("ids", ids)
        .query(rs -> {
          versions.put(rs.getObject("aggregate_id", UUID.class), rs.getLong("version"));
        });
    return versions;
  }

  long latestSeq() {
    return jdbc.sql("SELECT coalesce(max(seq), 0) FROM ledger.outbox_events")
        .query(Long.class)
        .single();
  }

  private static PendingEvent mapPending(ResultSet rs, int n) throws SQLException {
    return new PendingEvent(
        rs.getObject("id", UUID.class),
        rs.getLong("seq"),
        rs.getString("topic"),
        rs.getString("partition_key"),
        rs.getString("event_type"),
        rs.getString("payload"),
        rs.getInt("publish_attempts"));
  }
}
