package com.ledgerline.consumer;

import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
class DeadLetterRepository {

  private final JdbcClient jdbc;

  DeadLetterRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  boolean replayed(String dltTopic, int partition, long offset) {
    return jdbc.sql(
            "SELECT EXISTS (SELECT 1 FROM ledger.dead_letter_replays WHERE dlt_topic = :t"
                + " AND kafka_partition = :p AND kafka_offset = :o)")
        .param("t", dltTopic)
        .param("p", partition)
        .param("o", offset)
        .query(Boolean.class)
        .single();
  }

  void record(
      String dltTopic,
      int partition,
      long offset,
      String targetTopic,
      Optional<String> eventId,
      UUID replayId,
      UUID principal) {
    jdbc.sql(
            "INSERT INTO ledger.dead_letter_replays (dlt_topic, kafka_partition, kafka_offset,"
                + " target_topic, event_id, replay_id, replayed_by_api_key_id)"
                + " VALUES (:t, :p, :o, :target, :eventId, :replay, :principal)"
                + " ON CONFLICT DO NOTHING")
        .param("t", dltTopic)
        .param("p", partition)
        .param("o", offset)
        .param("target", targetTopic)
        .param("eventId", eventId.flatMap(DeadLetterRepository::uuid).orElse(null))
        .param("replay", replayId)
        .param("principal", principal)
        .update();
  }

  private static Optional<UUID> uuid(String value) {
    try {
      return Optional.of(UUID.fromString(value));
    } catch (IllegalArgumentException e) {
      return Optional.empty();
    }
  }
}
