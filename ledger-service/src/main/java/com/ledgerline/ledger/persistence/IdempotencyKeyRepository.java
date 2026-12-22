package com.ledgerline.ledger.persistence;

import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.StoredIdempotentResponse;
import com.ledgerline.ledger.domain.TransactionId;
import java.time.Duration;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

@Repository
public class IdempotencyKeyRepository {

  static final String CLAIM =
      "INSERT INTO ledger.idempotency_keys"
          + " (api_key_id, idempotency_key, ledger_id, operation, request_fingerprint)"
          + " VALUES (:apiKeyId, :key, :ledgerId, :operation, :fingerprint)"
          + " ON CONFLICT (api_key_id, idempotency_key) DO NOTHING"
          + " RETURNING idempotency_key";

  private final JdbcClient jdbc;

  IdempotencyKeyRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  /**
   * Bounds how long any lock wait in the current transaction may take, including the wait on the
   * idempotency key's unique index entry while another transaction holds it.
   */
  public void setLockTimeout(Duration timeout) {
    long millis = Math.max(1, timeout.toMillis());
    jdbc.sql("SET LOCAL lock_timeout = '" + millis + "ms'").update();
  }

  /**
   * Claims a key for the current transaction. Returns false if the key is already committed. While
   * another transaction holds an uncommitted claim on the same key, this waits until that
   * transaction ends: if it commits, the key exists and false is returned; if it rolls back, this
   * claim succeeds.
   */
  public boolean claim(
      PrincipalId principal,
      IdempotencyKey key,
      LedgerId ledgerId,
      String operation,
      byte[] fingerprint) {
    return jdbc.sql(CLAIM)
        .param("apiKeyId", principal.value())
        .param("key", key.value())
        .param("ledgerId", ledgerId.value())
        .param("operation", operation)
        .param("fingerprint", fingerprint)
        .query(String.class)
        .optional()
        .isPresent();
  }

  public Optional<StoredIdempotentResponse> findCompleted(
      PrincipalId principal, IdempotencyKey key) {
    return jdbc.sql(
            "SELECT transaction_id, resource_type, resource_id, response_status, response_body,"
                + " response_location, request_fingerprint"
                + " FROM ledger.idempotency_keys"
                + " WHERE api_key_id = :apiKeyId AND idempotency_key = :key"
                + " AND completed_at IS NOT NULL")
        .param("apiKeyId", principal.value())
        .param("key", key.value())
        .query((rs, n) -> {
          UUID transactionId = rs.getObject("transaction_id", UUID.class);
          return new StoredIdempotentResponse(
              Optional.ofNullable(transactionId).map(TransactionId::of),
              rs.getString("resource_type"),
              rs.getObject("resource_id", UUID.class),
              rs.getInt("response_status"),
              rs.getString("response_body"),
              rs.getString("response_location"),
              rs.getBytes("request_fingerprint"));
        })
        .optional();
  }

  /** Records the outcome of a claimed key; a key is completed exactly once. */
  public void complete(
      PrincipalId principal,
      IdempotencyKey key,
      TransactionId transactionId,
      String resourceType,
      UUID resourceId,
      int status,
      String body,
      String location) {
    int updated =
        jdbc.sql(
                "UPDATE ledger.idempotency_keys SET transaction_id = :transactionId,"
                    + " resource_type = :resourceType, resource_id = :resourceId,"
                    + " response_status = :status, response_body = :body,"
                    + " response_location = :location, completed_at = now()"
                    + " WHERE api_key_id = :apiKeyId AND idempotency_key = :key"
                    + " AND completed_at IS NULL")
            .param("transactionId", transactionId == null ? null : transactionId.value())
            .param("resourceType", resourceType)
            .param("resourceId", resourceId)
            .param("status", status)
            .param("body", body)
            .param("location", location)
            .param("apiKeyId", principal.value())
            .param("key", key.value())
            .update();
    if (updated != 1) {
      throw new IllegalStateException(
          "Idempotency key " + key + " was not claimed by this request");
    }
  }
}
