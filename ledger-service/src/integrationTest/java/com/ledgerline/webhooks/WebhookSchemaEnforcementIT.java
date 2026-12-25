package com.ledgerline.webhooks;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.payments.PaymentsApiTest;
import java.sql.Connection;
import java.sql.SQLException;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;

/**
 * Webhook tables reject illegal changes in the database itself, here exercised as the owner role
 * with raw SQL so that no application code or column privilege is involved.
 */
class WebhookSchemaEnforcementIT extends PaymentsApiTest {

  private static final String CHECK_VIOLATION = "23514";
  private static final String UNIQUE_VIOLATION = "23505";

  private UUID endpointId;
  private UUID deliveryId;

  @BeforeEach
  void setUp() {
    WebhookApi webhooks = new WebhookApi(this::call);
    PaymentFixture fixture = fixture(0, "0.00", null);
    endpointId =
        webhooks
            .register(admin, fixture.merchantId(), "http://127.0.0.1:9/hooks", "payment.captured")
            .id();
    Response ping = webhooks.test(admin, endpointId);
    assertThat(ping.status()).as(ping.text()).isEqualTo(202);
    deliveryId = UUID.fromString(ping.json().path("id").asString());
  }

  @AfterEach
  void keepTamperedRowsAwayFromDispatchers() throws SQLException {
    execute(
        "UPDATE ledger.webhook_endpoints SET status = 'DISABLED', disabled_reason = 'MANUAL',"
            + " updated_at = now() WHERE id = '"
            + endpointId
            + "' AND status = 'ENABLED'");
  }

  @Test
  void endpointIdentityIsImmutable() {
    rejected(
        "LL127",
        "UPDATE ledger.webhook_endpoints SET created_at = created_at - interval '1 day'"
            + " WHERE id = '"
            + endpointId
            + "'");
    rejected(
        "LL127",
        "UPDATE ledger.webhook_endpoints SET updated_at = updated_at - interval '1 day'"
            + " WHERE id = '"
            + endpointId
            + "'");
  }

  @Test
  void endpointsCannotSubscribeToPingsOrUnknownTypes() {
    rejected(
        CHECK_VIOLATION,
        "UPDATE ledger.webhook_endpoints"
            + " SET enabled_events = ARRAY['payment.captured', 'webhook.ping']"
            + " WHERE id = '"
            + endpointId
            + "'");
    rejected(
        CHECK_VIOLATION,
        "UPDATE ledger.webhook_endpoints"
            + " SET enabled_events = ARRAY['payment.teleported'] WHERE id = '"
            + endpointId
            + "'");
    rejected(
        CHECK_VIOLATION,
        "UPDATE ledger.webhook_endpoints SET status = 'DISABLED'"
            + " WHERE id = '"
            + endpointId
            + "'");
  }

  @Test
  void secretsChangeOnlyTheirStatusAndOnlyForward() {
    rejected(
        "LL128",
        "UPDATE ledger.webhook_secrets SET secret_ciphertext = secret_ciphertext || '\\x00'"
            + " WHERE endpoint_id = '"
            + endpointId
            + "'");
    rejected(
        "LL128",
        "UPDATE ledger.webhook_secrets SET key_id = 'other'"
            + " WHERE endpoint_id = '"
            + endpointId
            + "'");
    rejected(
        "LL128",
        "UPDATE ledger.webhook_secrets SET status = 'RETIRED', retires_at = now()"
            + " WHERE endpoint_id = '"
            + endpointId
            + "'");
  }

  @Test
  void anEndpointHasAtMostOneActiveSecret() {
    rejected(
        UNIQUE_VIOLATION,
        "INSERT INTO ledger.webhook_secrets (id, endpoint_id, key_id, nonce,"
            + " secret_ciphertext, status, created_by_api_key_id)"
            + " SELECT gen_random_uuid(), endpoint_id, key_id, nonce, secret_ciphertext, 'ACTIVE',"
            + " created_by_api_key_id FROM ledger.webhook_secrets WHERE endpoint_id = '"
            + endpointId
            + "'");
  }

  @Test
  void aDeliveryKeepsItsPayloadAndFollowsItsStateMachine() {
    String row = " WHERE id = '" + deliveryId + "'";
    rejected("LL129", "UPDATE ledger.webhook_deliveries SET payload = '{\"id\":1}'" + row);
    rejected("LL129", "UPDATE ledger.webhook_deliveries SET event_type = 'payment.failed'" + row);
    rejected(
        "LL129",
        "UPDATE ledger.webhook_deliveries SET status = 'SUCCEEDED',"
            + " attempt_count = 1, cycle_attempts = 1, next_attempt_at = NULL, completed_at = now()"
            + row);
    rejected(
        "LL129",
        "UPDATE ledger.webhook_deliveries SET status = 'DELIVERING',"
            + " lease_id = gen_random_uuid(), lease_until = now(), next_attempt_at = NULL,"
            + " cycle_attempts = 1"
            + row);
    rejected("LL129", "UPDATE ledger.webhook_deliveries SET redeliveries = 1" + row);
    rejected("LL129", "UPDATE ledger.webhook_deliveries SET attempt_count = 1" + row);
    rejected(
        "LL129",
        "UPDATE ledger.webhook_deliveries SET status = 'DELIVERING', attempt_count = 1,"
            + " cycle_attempts = 1, redeliveries = 1, lease_id = gen_random_uuid(),"
            + " lease_until = now(), next_attempt_at = NULL"
            + row);
  }

  @Test
  void aDeliveryNeverExceedsTheAttemptCapOfItsCycle() throws SQLException {
    String row = " WHERE id = '" + deliveryId + "'";
    rejected("LL132", "UPDATE ledger.webhook_deliveries SET max_attempts = 20" + row);
    rejected(
        CHECK_VIOLATION,
        "INSERT INTO ledger.webhook_deliveries (id, endpoint_id, event_id, event_type, payload,"
            + " status, next_attempt_at, max_attempts)"
            + " SELECT gen_random_uuid(), endpoint_id, gen_random_uuid(), event_type, payload,"
            + " 'PENDING', now(), 0 FROM ledger.webhook_deliveries"
            + row);
    execute(
        "UPDATE ledger.webhook_deliveries SET status = 'DELIVERING', attempt_count = 1,"
            + " cycle_attempts = 1, lease_id = gen_random_uuid(),"
            + " lease_until = now() - interval '1 minute', next_attempt_at = NULL"
            + row);
    execute("ALTER TABLE ledger.webhook_deliveries DISABLE TRIGGER webhook_deliveries_guard");
    try {
      execute(
          "UPDATE ledger.webhook_deliveries SET attempt_count = max_attempts,"
              + " cycle_attempts = max_attempts"
              + row);
    } finally {
      execute("ALTER TABLE ledger.webhook_deliveries ENABLE TRIGGER webhook_deliveries_guard");
    }
    rejected(
        "LL132",
        "UPDATE ledger.webhook_deliveries SET attempt_count = attempt_count + 1,"
            + " cycle_attempts = cycle_attempts + 1, lease_id = gen_random_uuid(),"
            + " lease_until = now() + interval '1 minute'"
            + row);
    execute(
        "UPDATE ledger.webhook_deliveries SET status = 'FAILED', lease_id = NULL,"
            + " lease_until = NULL, completed_at = now(),"
            + " last_error_class = 'ATTEMPTS_EXHAUSTED_UNRECORDED'"
            + row);
    execute(
        "UPDATE ledger.webhook_deliveries SET status = 'PENDING', cycle_attempts = 0,"
            + " max_attempts = 3, redeliveries = redeliveries + 1, next_attempt_at = now(),"
            + " completed_at = NULL"
            + row);
  }

  @Test
  void aDeliveryExistsOncePerEndpointAndEvent() {
    rejected(
        UNIQUE_VIOLATION,
        "INSERT INTO ledger.webhook_deliveries (id, endpoint_id, event_id,"
            + " event_type, payload, status, next_attempt_at, max_attempts)"
            + " SELECT gen_random_uuid(), endpoint_id, event_id, event_type, payload, 'PENDING',"
            + " now(), max_attempts"
            + " FROM ledger.webhook_deliveries WHERE id = '"
            + deliveryId
            + "'");
  }

  @Test
  void aCompletedDeliveryIsFinal() throws SQLException {
    UUID lease = UUID.randomUUID();
    execute(
        "UPDATE ledger.webhook_deliveries SET status = 'DELIVERING', attempt_count = 1,"
            + " cycle_attempts = 1, lease_id = '"
            + lease
            + "', lease_until = now() + interval '1 minute',"
            + " next_attempt_at = NULL WHERE id = '"
            + deliveryId
            + "'");
    execute(
        "UPDATE ledger.webhook_deliveries SET status = 'SUCCEEDED', lease_id = NULL,"
            + " lease_until = NULL, completed_at = now(), last_http_status = 200"
            + " WHERE id = '"
            + deliveryId
            + "'");
    rejected(
        "LL129",
        "UPDATE ledger.webhook_deliveries SET status = 'PENDING', redeliveries = 1,"
            + " cycle_attempts = 0, completed_at = NULL, next_attempt_at = now()"
            + " WHERE id = '"
            + deliveryId
            + "'");
    rejected(
        "LL129",
        "UPDATE ledger.webhook_deliveries SET last_http_status = 204"
            + " WHERE id = '"
            + deliveryId
            + "'");
  }

  @Test
  void attemptsAreFinishedOnceAndOtherwiseAppendOnly() throws SQLException {
    UUID attempt = UUID.randomUUID();
    execute(
        "INSERT INTO ledger.webhook_delivery_attempts (id, delivery_id, attempt_no, lease_id,"
            + " signed_with) SELECT '"
            + attempt
            + "', '"
            + deliveryId
            + "', 1, gen_random_uuid(),"
            + " ARRAY[id] FROM ledger.webhook_secrets WHERE endpoint_id = '"
            + endpointId
            + "'");
    String row = " WHERE id = '" + attempt + "'";
    rejected("LL130", "UPDATE ledger.webhook_delivery_attempts SET attempt_no = 2" + row);
    rejected(
        CHECK_VIOLATION,
        "UPDATE ledger.webhook_delivery_attempts SET finished_at = now(),"
            + " latency_ms = 5, error_class = 'not a class'"
            + row);
    rejected(
        CHECK_VIOLATION,
        "UPDATE ledger.webhook_delivery_attempts SET finished_at = now(), http_status = 500" + row);
    execute(
        "UPDATE ledger.webhook_delivery_attempts SET finished_at = now(), latency_ms = 5,"
            + " http_status = 500"
            + row);
    rejected("LL130", "UPDATE ledger.webhook_delivery_attempts SET http_status = 200" + row);
  }

  @Test
  void anIdempotencyKeyIsCompletedOnceAndNeverStoresASecret() throws SQLException {
    UUID apiKey = adminKeyId();
    String key = "enforcement-" + UUID.randomUUID();
    execute(
        "INSERT INTO ledger.webhook_idempotency_keys (api_key_id, idempotency_key, operation,"
            + " request_fingerprint) VALUES ('"
            + apiKey
            + "', '"
            + key
            + "', 'REDELIVER',"
            + " sha256('x'))");
    String row = " WHERE idempotency_key = '" + key + "'";
    rejected(
        CHECK_VIOLATION,
        "UPDATE ledger.webhook_idempotency_keys SET completed_at = now(),"
            + " resource_id = gen_random_uuid(), response_status = 201,"
            + " response_body = '{\"secret\":\"whsec_abc\"}', response_location = '/v1/x'"
            + row);
    rejected(
        CHECK_VIOLATION,
        "UPDATE ledger.webhook_idempotency_keys SET completed_at = now(),"
            + " resource_id = gen_random_uuid(), response_status = 202"
            + row);
    execute(
        "UPDATE ledger.webhook_idempotency_keys SET completed_at = now(),"
            + " resource_id = gen_random_uuid(), response_status = 202, response_body = '{}',"
            + " response_location = '/v1/x'"
            + row);
    rejected("LL131", "UPDATE ledger.webhook_idempotency_keys SET response_status = 200" + row);
    rejected(
        "LL131",
        "UPDATE ledger.webhook_idempotency_keys SET request_fingerprint = sha256('y')" + row);
  }

  @ParameterizedTest
  @ValueSource(
      strings = {
        "webhook_endpoints",
        "webhook_secrets",
        "webhook_deliveries",
        "webhook_delivery_attempts",
        "webhook_idempotency_keys"
      })
  void rowsAreNeverDeletedOrTruncated(String table) throws SQLException {
    execute(
        "INSERT INTO ledger.webhook_delivery_attempts (id, delivery_id, attempt_no, lease_id,"
            + " signed_with) SELECT gen_random_uuid(), '"
            + deliveryId
            + "', 1, gen_random_uuid(), ARRAY[id] FROM ledger.webhook_secrets WHERE endpoint_id = '"
            + endpointId
            + "'");
    assertThatThrownBy(() -> execute("DELETE FROM ledger." + table))
        .isInstanceOfSatisfying(
            SQLException.class, e -> assertThat(e.getSQLState()).startsWith("LL"));
    assertThatThrownBy(() -> execute("TRUNCATE ledger." + table + " CASCADE"))
        .isInstanceOfSatisfying(
            SQLException.class, e -> assertThat(e.getSQLState()).startsWith("LL"));
  }

  private UUID adminKeyId() throws SQLException {
    try (Connection owner = connectAsOwner();
        var query =
            owner.prepareStatement(
                "SELECT created_by_api_key_id FROM ledger.webhook_endpoints WHERE id = ?")) {
      query.setObject(1, endpointId);
      try (var rs = query.executeQuery()) {
        rs.next();
        return rs.getObject(1, UUID.class);
      }
    }
  }

  private static void rejected(String sqlState, String statement) {
    assertThatThrownBy(() -> execute(statement))
        .as(statement)
        .isInstanceOfSatisfying(
            SQLException.class, e -> assertThat(e.getSQLState()).isEqualTo(sqlState));
  }

  private static void execute(String statement) throws SQLException {
    try (Connection owner = connectAsOwner();
        var sql = owner.createStatement()) {
      sql.execute(statement);
    }
  }
}
