package com.ledgerline.webhooks.persistence;

import java.time.Duration;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * Idempotency keys of webhook administration. A key is claimed in the transaction that performs the
 * operation and completed with the response before that transaction commits, so a committed key
 * always carries its response.
 */
@Repository
public class WebhookIdempotencyRepository {

  /** A committed key with its stored response. */
  public record StoredKey(
      String operation, byte[] fingerprint, int status, String body, String location) {}

  private final JdbcClient jdbc;

  WebhookIdempotencyRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /**
   * Bounds every lock wait of the current transaction, including a wait on a key held elsewhere.
   */
  public void setLockTimeout(Duration timeout) {
    long millis = Math.max(1, timeout.toMillis());
    jdbc.sql("SET LOCAL lock_timeout = '" + millis + "ms'").update();
  }

  /**
   * Claims a key for the current transaction. Returns false if the key is already committed. While
   * another transaction holds an uncommitted claim on the key, this waits for it to end.
   */
  public boolean claim(UUID apiKeyId, String key, String operation, byte[] fingerprint) {
    return jdbc.sql(
            "INSERT INTO ledger.webhook_idempotency_keys"
                + " (api_key_id, idempotency_key, operation, request_fingerprint)"
                + " VALUES (:apiKeyId, :key, :operation, :fingerprint)"
                + " ON CONFLICT (api_key_id, idempotency_key) DO NOTHING"
                + " RETURNING idempotency_key")
        .param("apiKeyId", apiKeyId)
        .param("key", key)
        .param("operation", operation)
        .param("fingerprint", fingerprint)
        .query(String.class)
        .optional()
        .isPresent();
  }

  public void complete(
      UUID apiKeyId, String key, UUID resourceId, int status, String body, String location) {
    jdbc.sql(
            "UPDATE ledger.webhook_idempotency_keys SET resource_id = :resourceId,"
                + " response_status = :status, response_body = :body,"
                + " response_location = :location, completed_at = now()"
                + " WHERE api_key_id = :apiKeyId AND idempotency_key = :key")
        .param("apiKeyId", apiKeyId)
        .param("key", key)
        .param("resourceId", resourceId)
        .param("status", status)
        .param("body", body)
        .param("location", location)
        .update();
  }

  public Optional<StoredKey> find(UUID apiKeyId, String key) {
    return jdbc.sql(
            "SELECT operation, request_fingerprint, response_status, response_body,"
                + " response_location FROM ledger.webhook_idempotency_keys"
                + " WHERE api_key_id = :apiKeyId AND idempotency_key = :key"
                + " AND completed_at IS NOT NULL")
        .param("apiKeyId", apiKeyId)
        .param("key", key)
        .query((rs, n) ->
            new StoredKey(
                rs.getString("operation"),
                rs.getBytes("request_fingerprint"),
                rs.getInt("response_status"),
                rs.getString("response_body"),
                rs.getString("response_location")))
        .optional();
  }
}
