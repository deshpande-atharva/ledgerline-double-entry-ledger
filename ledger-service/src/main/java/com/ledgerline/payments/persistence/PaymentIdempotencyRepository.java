package com.ledgerline.payments.persistence;

import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payments.domain.PaymentId;
import java.time.Duration;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/**
 * Idempotency keys of payment operations. A key is bound to its payment when it is claimed, in the
 * transaction that starts the operation; a replay returns that payment's current state.
 */
@Repository
public class PaymentIdempotencyRepository {

  /** A committed key: the operation it started, its payment and its request fingerprint. */
  public record BoundKey(String operation, PaymentId paymentId, byte[] fingerprint) {}

  private final JdbcClient jdbc;

  PaymentIdempotencyRepository(JdbcClient jdbc) {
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
   * Claims a key for the current transaction and binds it to {@code paymentId}. Returns false if
   * the key is already committed. While another transaction holds an uncommitted claim on the key,
   * this waits for that transaction to end.
   */
  public boolean claim(
      PrincipalId principal,
      IdempotencyKey key,
      String operation,
      PaymentId paymentId,
      byte[] fingerprint) {
    return jdbc.sql(
            "INSERT INTO ledger.payment_idempotency_keys"
                + " (api_key_id, idempotency_key, operation, payment_id, request_fingerprint)"
                + " VALUES (:apiKeyId, :key, :operation, :paymentId, :fingerprint)"
                + " ON CONFLICT (api_key_id, idempotency_key) DO NOTHING"
                + " RETURNING idempotency_key")
        .param("apiKeyId", principal.value())
        .param("key", key.value())
        .param("operation", operation)
        .param("paymentId", paymentId.value())
        .param("fingerprint", fingerprint)
        .query(String.class)
        .optional()
        .isPresent();
  }

  public Optional<BoundKey> find(PrincipalId principal, IdempotencyKey key) {
    return jdbc.sql(
            "SELECT operation, payment_id, request_fingerprint FROM ledger.payment_idempotency_keys"
                + " WHERE api_key_id = :apiKeyId AND idempotency_key = :key")
        .param("apiKeyId", principal.value())
        .param("key", key.value())
        .query((rs, n) ->
            new BoundKey(
                rs.getString("operation"),
                PaymentId.of(rs.getObject("payment_id", UUID.class)),
                rs.getBytes("request_fingerprint")))
        .optional();
  }
}
