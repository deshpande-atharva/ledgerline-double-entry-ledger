package com.ledgerline.webhooks.persistence;

import com.ledgerline.webhooks.domain.DisabledReason;
import com.ledgerline.webhooks.domain.EndpointStatus;
import com.ledgerline.webhooks.domain.WebhookEndpoint;
import com.ledgerline.webhooks.domain.WebhookEventType;
import java.sql.Array;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.OffsetDateTime;
import java.util.Arrays;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;

/** Webhook endpoints. */
@Repository
public class WebhookEndpointRepository {

  private static final String COLUMNS =
      "id, ledger_id, merchant_id, url, enabled_events, status, disabled_reason,"
          + " created_by_api_key_id, updated_by_api_key_id, created_at, updated_at";

  private final JdbcClient jdbc;

  WebhookEndpointRepository(JdbcClient jdbc) {
    this.jdbc = jdbc;
  }

  public WebhookEndpoint insert(
      UUID id,
      UUID ledgerId,
      UUID merchantId,
      String url,
      List<WebhookEventType> events,
      UUID principal) {
    return jdbc.sql(
            "INSERT INTO ledger.webhook_endpoints (id, ledger_id, merchant_id, url,"
                + " enabled_events, status, created_by_api_key_id, updated_by_api_key_id)"
                + " VALUES (:id, :ledgerId, :merchantId, :url,"
                + " string_to_array(:events, ','), 'ENABLED', :principal, :principal)"
                + " RETURNING "
                + COLUMNS)
        .param("id", id)
        .param("ledgerId", ledgerId)
        .param("merchantId", merchantId)
        .param("url", url)
        .param("events", wire(events))
        .param("principal", principal)
        .query(WebhookEndpointRepository::endpoint)
        .single();
  }

  public Optional<WebhookEndpoint> find(UUID id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.webhook_endpoints WHERE id = :id")
        .param("id", id)
        .query(WebhookEndpointRepository::endpoint)
        .optional();
  }

  /** The endpoint with its row locked until the transaction ends. */
  public Optional<WebhookEndpoint> lock(UUID id) {
    return jdbc.sql(
            "SELECT " + COLUMNS + " FROM ledger.webhook_endpoints WHERE id = :id FOR UPDATE")
        .param("id", id)
        .query(WebhookEndpointRepository::endpoint)
        .optional();
  }

  public List<WebhookEndpoint> forMerchant(UUID merchantId) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.webhook_endpoints WHERE merchant_id = :merchantId"
                + " ORDER BY created_at, id")
        .param("merchantId", merchantId)
        .query(WebhookEndpointRepository::endpoint)
        .list();
  }

  /**
   * The merchant's enabled endpoints subscribed to {@code type}, share-locked until the transaction
   * ends, so an endpoint cannot be disabled between this read and the deliveries created for it.
   */
  public List<WebhookEndpoint> subscribed(UUID merchantId, WebhookEventType type) {
    return jdbc.sql(
            "SELECT "
                + COLUMNS
                + " FROM ledger.webhook_endpoints WHERE merchant_id = :merchantId"
                + " AND status = 'ENABLED' AND :type = ANY (enabled_events) ORDER BY id FOR SHARE")
        .param("merchantId", merchantId)
        .param("type", type.wireName())
        .query(WebhookEndpointRepository::endpoint)
        .list();
  }

  /** The endpoint, share-locked until the transaction ends. */
  public Optional<WebhookEndpoint> share(UUID id) {
    return jdbc.sql("SELECT " + COLUMNS + " FROM ledger.webhook_endpoints WHERE id = :id FOR SHARE")
        .param("id", id)
        .query(WebhookEndpointRepository::endpoint)
        .optional();
  }

  public WebhookEndpoint update(
      UUID id,
      String url,
      List<WebhookEventType> events,
      EndpointStatus status,
      Optional<DisabledReason> reason,
      UUID principal) {
    return jdbc.sql(
            "UPDATE ledger.webhook_endpoints SET url = :url,"
                + " enabled_events = string_to_array(:events, ','), status = :status,"
                + " disabled_reason = :reason, updated_by_api_key_id = :principal,"
                + " updated_at = greatest(now(), updated_at) WHERE id = :id RETURNING "
                + COLUMNS)
        .param("id", id)
        .param("url", url)
        .param("events", wire(events))
        .param("status", status.name())
        .param("reason", reason.map(Enum::name).orElse(null))
        .param("principal", principal)
        .query(WebhookEndpointRepository::endpoint)
        .single();
  }

  private static String wire(List<WebhookEventType> events) {
    return String.join(",", events.stream().map(WebhookEventType::wireName).toList());
  }

  static WebhookEndpoint endpoint(ResultSet rs, int row) throws SQLException {
    Array array = rs.getArray("enabled_events");
    List<WebhookEventType> events =
        Arrays.stream((String[]) array.getArray())
            .map(name ->
                WebhookEventType.fromWireName(name)
                    .orElseThrow(() -> new IllegalStateException("unknown event type " + name)))
            .toList();
    return new WebhookEndpoint(
        rs.getObject("id", UUID.class),
        rs.getObject("ledger_id", UUID.class),
        rs.getObject("merchant_id", UUID.class),
        rs.getString("url"),
        events,
        EndpointStatus.valueOf(rs.getString("status")),
        Optional.ofNullable(rs.getString("disabled_reason")).map(DisabledReason::valueOf),
        rs.getObject("created_by_api_key_id", UUID.class),
        rs.getObject("updated_by_api_key_id", UUID.class),
        rs.getObject("created_at", OffsetDateTime.class).toInstant(),
        rs.getObject("updated_at", OffsetDateTime.class).toInstant());
  }
}
