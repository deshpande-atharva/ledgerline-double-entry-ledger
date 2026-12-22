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
          + " (api_key_id, idempotency_key, ledger_id, request_fingerprint)"
          + " VALUES (:apiKeyId, :key, :ledgerId, :fingerprint)"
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
      PrincipalId principal, IdempotencyKey key, LedgerId ledgerId, byte[] fingerprint) {
    return jdbc.sql(CLAIM)
        .param("apiKeyId", principal.value())
        .param("key", key.value())
        .param("ledgerId", ledgerId.value())
        .param("fingerprint", fingerprint)
        .query(String.class)
        .optional()
        .isPresent();
  }

  public Optional<StoredIdempotentResponse> findCompleted(
      PrincipalId principal, IdempotencyKey key) {
    return jdbc.sql(
            "SELECT transaction_id, response_status, response_body, request_fingerprint"
                + " FROM ledger.idempotency_keys"
                + " WHERE api_key_id = :apiKeyId AND idempotency_key = :key"
                + " AND completed_at IS NOT NULL")
        .param("apiKeyId", principal.value())
        .param("key", key.value())
        .query((rs, n) ->
            new StoredIdempotentResponse(
                TransactionId.of(rs.getObject("transaction_id", UUID.class)),
                rs.getInt("response_status"),
                rs.getString("response_body"),
                rs.getBytes("request_fingerprint")))
        .optional();
  }

  public void complete(
      PrincipalId principal,
      IdempotencyKey key,
      TransactionId transactionId,
      int status,
      String body) {
    int updated =
        jdbc.sql(
                "UPDATE ledger.idempotency_keys SET transaction_id = :transactionId,"
                    + " response_status = :status, response_body = :body, completed_at = now()"
                    + " WHERE api_key_id = :apiKeyId AND idempotency_key = :key"
                    + " AND completed_at IS NULL")
            .param("transactionId", transactionId.value())
            .param("status", status)
            .param("body", body)
            .param("apiKeyId", principal.value())
            .param("key", key.value())
            .update();
    if (updated != 1) {
      throw new IllegalStateException(
          "Idempotency key " + key + " was not claimed by this request");
    }
  }
}
