package com.ledgerline.consumer;

import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
class ConsumerRepository {

  record Parked(UUID eventId, String topic, int partition, long offset, byte[] payload) {}

  private final JdbcClient jdbc;

  ConsumerRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  void lockAggregate(String consumer, String aggregateType, UUID aggregateId) {
    jdbc.sql("SELECT pg_advisory_xact_lock(hashtextextended(:key, 0))")
        .param("key", consumer + "/" + aggregateType + "/" + aggregateId)
        .query((rs, n) -> 1)
        .single();
  }

  boolean known(String consumer, UUID eventId) {
    return jdbc.sql(
            "SELECT EXISTS (SELECT 1 FROM ledger.consumed_events WHERE consumer_name = :c"
                + " AND event_id = :e) OR EXISTS (SELECT 1 FROM ledger.parked_events"
                + " WHERE consumer_name = :c AND event_id = :e)")
        .param("c", consumer)
        .param("e", eventId)
        .query(Boolean.class)
        .single();
  }

  /** Writes the inbox row; returns false if the event was already consumed. */
  boolean insertConsumed(String consumer, IncomingEvent e) {
    return jdbc.sql(
                "INSERT INTO ledger.consumed_events (consumer_name, event_id, aggregate_type,"
                    + " aggregate_id, aggregate_version, topic, kafka_partition, kafka_offset)"
                    + " VALUES (:c, :e, :type, :id, :version, :topic, :partition, :offset)"
                    + " ON CONFLICT (consumer_name, event_id) DO NOTHING")
            .param("c", consumer)
            .param("e", e.eventId())
            .param("type", e.aggregateType())
            .param("id", e.aggregateId())
            .param("version", e.aggregateVersion())
            .param("topic", e.topic())
            .param("partition", e.partition())
            .param("offset", e.offset())
            .update()
        == 1;
  }

  /** Locks the consumer's position for an aggregate, creating it at 0 if absent. */
  long lockPosition(String consumer, String aggregateType, UUID aggregateId) {
    return jdbc.sql(
            "SELECT last_version FROM ledger.consumer_positions WHERE consumer_name = :c"
                + " AND aggregate_type = :type AND aggregate_id = :id FOR UPDATE")
        .param("c", consumer)
        .param("type", aggregateType)
        .param("id", aggregateId)
        .query(Long.class)
        .optional()
        .orElse(0L);
  }

  void advance(String consumer, String aggregateType, UUID aggregateId, long version) {
    jdbc.sql(
            "INSERT INTO ledger.consumer_positions (consumer_name, aggregate_type, aggregate_id,"
                + " last_version) VALUES (:c, :type, :id, :version)"
                + " ON CONFLICT (consumer_name, aggregate_type, aggregate_id) DO UPDATE"
                + " SET last_version = EXCLUDED.last_version, updated_at = now()")
        .param("c", consumer)
        .param("type", aggregateType)
        .param("id", aggregateId)
        .param("version", version)
        .update();
  }

  void park(String consumer, IncomingEvent e) {
    jdbc.sql(
            "INSERT INTO ledger.parked_events (consumer_name, event_id, aggregate_type,"
                + " aggregate_id, aggregate_version, topic, kafka_partition, kafka_offset, payload)"
                + " VALUES (:c, :e, :type, :id, :version, :topic, :partition, :offset, :payload)"
                + " ON CONFLICT DO NOTHING")
        .param("c", consumer)
        .param("e", e.eventId())
        .param("type", e.aggregateType())
        .param("id", e.aggregateId())
        .param("version", e.aggregateVersion())
        .param("topic", e.topic())
        .param("partition", e.partition())
        .param("offset", e.offset())
        .param("payload", e.payload())
        .update();
  }

  Optional<Parked> takeParked(
      String consumer, String aggregateType, UUID aggregateId, long version) {
    return jdbc.sql(
            "DELETE FROM ledger.parked_events WHERE consumer_name = :c AND aggregate_type = :type"
                + " AND aggregate_id = :id AND aggregate_version = :version"
                + " RETURNING event_id, topic, kafka_partition, kafka_offset, payload")
        .param("c", consumer)
        .param("type", aggregateType)
        .param("id", aggregateId)
        .param("version", version)
        .query((rs, n) ->
            new Parked(
                rs.getObject("event_id", UUID.class),
                rs.getString("topic"),
                rs.getInt("kafka_partition"),
                rs.getLong("kafka_offset"),
                rs.getBytes("payload")))
        .optional();
  }

  long consumedCount(String consumer) {
    return jdbc.sql("SELECT count(*) FROM ledger.consumed_events WHERE consumer_name = :c")
        .param("c", consumer)
        .query(Long.class)
        .single();
  }

  long parkedCount(String consumer) {
    return jdbc.sql("SELECT count(*) FROM ledger.parked_events WHERE consumer_name = :c")
        .param("c", consumer)
        .query(Long.class)
        .single();
  }
}
