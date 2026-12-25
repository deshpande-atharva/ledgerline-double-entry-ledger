package com.ledgerline.webhooks.persistence;

import com.ledgerline.webhooks.domain.WebhookSecret;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Duration;
import java.time.OffsetDateTime;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** Encrypted webhook signing secrets. */
@Repository
public class WebhookSecretRepository {

  private static final String COLUMNS =
      "id, endpoint_id, key_id, nonce, secret_ciphertext, status, retires_at, created_at";

  private final JdbcClient jdbc;

  WebhookSecretRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  public void insert(
      UUID id, UUID endpointId, String keyId, byte[] nonce, byte[] ciphertext, UUID principal) {
    jdbc.sql(
            "INSERT INTO ledger.webhook_secrets (id, endpoint_id, key_id, nonce,"
                + " secret_ciphertext, status, created_by_api_key_id)"
                + " VALUES (:id, :endpointId, :keyId, :nonce, :ciphertext, 'ACTIVE', :principal)")
        .param("id", id)
        .param("endpointId", endpointId)
        .param("keyId", keyId)
        .param("nonce", nonce)
        .param("ciphertext", ciphertext)
        .param("principal", principal)
        .update();
  }

  /**
   * Moves the endpoint's ACTIVE secret to RETIRING until {@code overlap} from now; returns its
   * retirement time, or empty if there was none.
   */
  public Optional<OffsetDateTime> retireActive(UUID endpointId, Duration overlap) {
    return jdbc.sql(
            "UPDATE ledger.webhook_secrets SET status = 'RETIRING',"
                + " retires_at = now() + make_interval(secs => :seconds)"
                + " WHERE endpoint_id = :endpointId AND status = 'ACTIVE' RETURNING retires_at")
        .param("endpointId", endpointId)
        .param("seconds", (double) overlap.toMillis() / 1000.0)
        .query((rs, n) -> rs.getObject("retires_at", OffsetDateTime.class))
        .optional();
  }

  /** The secrets that sign the endpoint's webhooks now: ACTIVE, and RETIRING not yet past due. */
  public List<WebhookSecret> signing(UUID endpointId) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.webhook_secrets WHERE endpoint_id = :endpointId"
                + " AND (status = 'ACTIVE' OR (status = 'RETIRING' AND retires_at > now()))"
                + " ORDER BY created_at DESC, id")
        .param("endpointId", endpointId)
        .query(WebhookSecretRepository::secret)
        .list();
  }

  public List<WebhookSecret> forEndpoint(UUID endpointId) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.webhook_secrets WHERE endpoint_id = :endpointId"
                + " ORDER BY created_at DESC, id")
        .param("endpointId", endpointId)
        .query(WebhookSecretRepository::secret)
        .list();
  }

  /** Retires every RETIRING secret past its retirement time; returns how many. */
  public int retireDue() {
    return jdbc.sql(
            "UPDATE ledger.webhook_secrets SET status = 'RETIRED'"
                + " WHERE status = 'RETIRING' AND retires_at <= now()")
        .update();
  }

  static WebhookSecret secret(ResultSet rs, int row) throws SQLException {
    return new WebhookSecret(
        rs.getObject("id", UUID.class),
        rs.getObject("endpoint_id", UUID.class),
        rs.getString("key_id"),
        rs.getBytes("nonce"),
        rs.getBytes("secret_ciphertext"),
        WebhookSecret.SecretStatus.valueOf(rs.getString("status")),
        Optional.ofNullable(rs.getObject("retires_at", OffsetDateTime.class))
            .map(OffsetDateTime::toInstant),
        rs.getObject("created_at", OffsetDateTime.class).toInstant());
  }
}
