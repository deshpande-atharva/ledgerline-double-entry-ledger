package com.ledgerline.webhooks;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.payments.PaymentsApiTest;
import com.ledgerline.security.IssuedApiKey;
import com.ledgerline.security.Scope;
import java.sql.ResultSet;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.CsvSource;
import org.springframework.beans.factory.annotation.Autowired;
import tools.jackson.databind.JsonNode;

/** Administration of webhook endpoints over the API. The dispatcher is off in this context. */
class WebhookApiIT extends PaymentsApiTest {

  private static final String RECEIVER = "http://127.0.0.1:9/hooks";

  @Autowired ScriptedHostResolver dns;

  private WebhookApi webhooks;
  private PaymentFixture fixture;

  @BeforeEach
  void setUp() {
    webhooks = new WebhookApi(this::call);
    fixture = fixture(0, "0.00", null);
  }

  @AfterEach
  void forgetScriptedNames() {
    dns.forget("merchant.example");
    dns.forget("rebinding.example");
  }

  @Test
  void anEndpointIsCreatedWithItsSecretShownOnce() {
    String key = UUID.randomUUID().toString();
    Response created =
        webhooks.create(admin, fixture.merchantId(), key, RECEIVER, List.of("payment.captured"));
    assertThat(created.status()).as(created.text()).isEqualTo(201);
    assertThat(created.headers().getFirst("Idempotent-Replayed")).isEqualTo("false");
    JsonNode endpoint = created.json().path("endpoint");
    UUID id = UUID.fromString(endpoint.path("id").asString());
    assertThat(created.headers().getLocation()).hasToString("/v1/webhook-endpoints/" + id);
    assertThat(endpoint.path("status").asString()).isEqualTo("ENABLED");
    assertThat(endpoint.path("secrets")).hasSize(1);
    String secret = created.json().path("secret").asString();
    assertThat(secret).startsWith("whsec_").hasSizeGreaterThanOrEqualTo(6 + 43);

    Response replay =
        webhooks.create(admin, fixture.merchantId(), key, RECEIVER, List.of("payment.captured"));
    assertThat(replay.status()).isEqualTo(201);
    assertThat(replay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(replay.headers().getLocation()).isEqualTo(created.headers().getLocation());
    assertThat(replay.json().path("endpoint")).isEqualTo(endpoint);
    assertThat(replay.json().path("secret").isNull()).isTrue();
    assertThat(replay.text()).doesNotContain(secret).doesNotContain("whsec_");

    Response detail = webhooks.get(admin, "/v1/webhook-endpoints/" + id);
    assertThat(detail.status()).isEqualTo(200);
    assertThat(detail.text()).doesNotContain(secret).doesNotContain("whsec_");
    Response list =
        webhooks.get(admin, "/v1/merchants/" + fixture.merchantId() + "/webhook-endpoints");
    assertThat(list.json().path("endpoints")).hasSize(1);
    assertThat(list.text()).doesNotContain("whsec_");
  }

  @Test
  void theSecretIsStoredOnlyEncrypted() throws Exception {
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, fixture.merchantId(), RECEIVER, "payment.captured");
    String random = endpoint.secret().substring("whsec_".length());
    try (var owner = connectAsOwner();
        var query =
            owner.prepareStatement(
                "SELECT key_id, encode(secret_ciphertext, 'escape') AS c, encode(secret_ciphertext, 'base64') AS b"
                    + " FROM ledger.webhook_secrets WHERE endpoint_id = ?")) {
      query.setObject(1, endpoint.id());
      try (ResultSet rs = query.executeQuery()) {
        assertThat(rs.next()).isTrue();
        assertThat(rs.getString("key_id")).isEqualTo(WEBHOOK_KEY_ID);
        assertThat(rs.getString("c")).doesNotContain(random).doesNotContain("whsec_");
        assertThat(rs.getString("b")).doesNotContain(random);
      }
    }
    try (var owner = connectAsOwner();
        var query =
            owner.prepareStatement(
                "SELECT count(*) FROM ledger.webhook_idempotency_keys WHERE response_body LIKE ?")) {
      query.setString(1, "%" + random + "%");
      try (ResultSet rs = query.executeQuery()) {
        rs.next();
        assertThat(rs.getLong(1)).isZero();
      }
    }
  }

  @Test
  void reusingAKeyForADifferentRequestIsRejected() {
    String key = UUID.randomUUID().toString();
    assertThat(
            webhooks
                .create(admin, fixture.merchantId(), key, RECEIVER, List.of("payment.captured"))
                .status())
        .isEqualTo(201);
    Response other =
        webhooks.create(admin, fixture.merchantId(), key, RECEIVER, List.of("payment.refunded"));
    assertThat(other.status()).isEqualTo(422);
    assertThat(other.code()).isEqualTo("IDEMPOTENCY_KEY_REUSED");
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, fixture.merchantId(), RECEIVER, "payment.captured");
    Response rotation = webhooks.rotate(admin, endpoint.id(), key);
    assertThat(rotation.status()).isEqualTo(422);
    assertThat(rotation.code()).isEqualTo("IDEMPOTENCY_KEY_REUSED");
    assertThat(
            webhooks
                .create(admin, fixture.merchantId(), null, RECEIVER, List.of("payment.captured"))
                .code())
        .isEqualTo("IDEMPOTENCY_KEY_REQUIRED");
  }

  @ParameterizedTest
  @CsvSource({
    "http://merchant.example/hooks, INVALID_WEBHOOK_URL",
    "https://user:pw@merchant.example/hooks, INVALID_WEBHOOK_URL",
    "https://merchant.example:6379/hooks, INVALID_WEBHOOK_URL",
    "https://127.0.0.2/hooks, WEBHOOK_URL_NOT_ALLOWED",
    "https://10.1.2.3/hooks, WEBHOOK_URL_NOT_ALLOWED",
    "https://192.168.0.10/hooks, WEBHOOK_URL_NOT_ALLOWED",
    "https://169.254.169.254/latest/meta-data, WEBHOOK_URL_NOT_ALLOWED",
    "https://100.64.0.1/hooks, WEBHOOK_URL_NOT_ALLOWED",
    "https://[::1]/hooks, WEBHOOK_URL_NOT_ALLOWED",
    "https://[fd00::1]/hooks, WEBHOOK_URL_NOT_ALLOWED",
    "https://[::ffff:10.0.0.1]/hooks, WEBHOOK_URL_NOT_ALLOWED",
    "https://no-such-host.invalid/hooks, WEBHOOK_URL_NOT_ALLOWED"
  })
  void unsafeUrlsAreRejectedAtRegistration(String url, String code) {
    Response rejected =
        webhooks.create(
            admin,
            fixture.merchantId(),
            UUID.randomUUID().toString(),
            url,
            List.of("payment.captured"));
    assertThat(rejected.status()).isEqualTo(code.equals("INVALID_WEBHOOK_URL") ? 400 : 422);
    assertThat(rejected.code()).isEqualTo(code);
  }

  @Test
  void aHostNameResolvingToAPrivateAddressIsRejected() {
    dns.answer("merchant.example", "93.184.216.34", "10.0.0.7");
    Response rejected =
        webhooks.create(
            admin,
            fixture.merchantId(),
            UUID.randomUUID().toString(),
            "https://merchant.example/hooks",
            List.of("payment.captured"));
    assertThat(rejected.code()).isEqualTo("WEBHOOK_URL_NOT_ALLOWED");
    dns.answer("merchant.example", "93.184.216.34");
    assertThat(
            webhooks.register(
                admin, fixture.merchantId(), "https://merchant.example/hooks", "payment.captured"))
        .isNotNull();
  }

  @Test
  void invalidEventTypesAreRejected() {
    for (List<String> events :
        List.of(
            List.<String>of(),
            List.of("payment.unknown"),
            List.of("webhook.ping"),
            List.of("payment.captured", "payment.captured"))) {
      Response rejected =
          webhooks.create(
              admin, fixture.merchantId(), UUID.randomUUID().toString(), RECEIVER, events);
      assertThat(rejected.status()).as("%s", events).isEqualTo(400);
      assertThat(rejected.code()).isIn("INVALID_WEBHOOK_EVENT_TYPES", "VALIDATION_FAILED");
    }
  }

  @Test
  void changesAreValidatedAndDisablingCancelsPendingDeliveries() {
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, fixture.merchantId(), RECEIVER, "payment.captured");
    Response ping = webhooks.test(admin, endpoint.id());
    assertThat(ping.status()).as(ping.text()).isEqualTo(202);
    UUID delivery = UUID.fromString(ping.json().path("id").asString());
    assertThat(ping.json().path("status").asString()).isEqualTo("PENDING");
    assertThat(ping.json().path("eventType").asString()).isEqualTo("webhook.ping");

    Response unsafe = webhooks.patch(admin, endpoint.id(), "{\"url\":\"https://10.0.0.1/x\"}");
    assertThat(unsafe.code()).isEqualTo("WEBHOOK_URL_NOT_ALLOWED");

    Response changed =
        webhooks.patch(
            admin,
            endpoint.id(),
            "{\"enabledEvents\":[\"payment.captured\",\"refund.succeeded\"],\"status\":\"DISABLED\"}");
    assertThat(changed.status()).as(changed.text()).isEqualTo(200);
    assertThat(changed.json().path("status").asString()).isEqualTo("DISABLED");
    assertThat(changed.json().path("disabledReason").asString()).isEqualTo("MANUAL");
    assertThat(changed.json().path("enabledEvents")).hasSize(2);
    assertThat(webhooks.delivery(admin, delivery).json().path("status").asString())
        .isEqualTo("CANCELED");
    assertThat(webhooks.test(admin, endpoint.id()).code()).isEqualTo("WEBHOOK_ENDPOINT_DISABLED");
    assertThat(webhooks.redeliver(admin, delivery, UUID.randomUUID().toString()).code())
        .isEqualTo("WEBHOOK_ENDPOINT_DISABLED");

    Response enabled = webhooks.patch(admin, endpoint.id(), "{\"status\":\"ENABLED\"}");
    assertThat(enabled.json().path("disabledReason").isNull()).isTrue();
    assertThat(webhooks.delivery(admin, delivery).json().path("status").asString())
        .as("enabling does not restore canceled deliveries")
        .isEqualTo("CANCELED");

    String key = UUID.randomUUID().toString();
    Response redelivered = webhooks.redeliver(admin, delivery, key);
    assertThat(redelivered.status()).as(redelivered.text()).isEqualTo(202);
    assertThat(redelivered.json().path("status").asString()).isEqualTo("PENDING");
    assertThat(redelivered.json().path("redeliveries").asInt()).isEqualTo(1);
    Response replay = webhooks.redeliver(admin, delivery, key);
    assertThat(replay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(replay.body()).isEqualTo(redelivered.body());
    Response again = webhooks.redeliver(admin, delivery, UUID.randomUUID().toString());
    assertThat(again.status()).isEqualTo(409);
    assertThat(again.code()).isEqualTo("WEBHOOK_DELIVERY_NOT_REDELIVERABLE");
  }

  @Test
  void rotationKeepsThePreviousSecretSigningUntilItRetires() {
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, fixture.merchantId(), RECEIVER, "payment.captured");
    String key = UUID.randomUUID().toString();
    Response rotated = webhooks.rotate(admin, endpoint.id(), key);
    assertThat(rotated.status()).as(rotated.text()).isEqualTo(201);
    String secret = rotated.json().path("secret").asString();
    assertThat(secret).startsWith("whsec_").isNotEqualTo(endpoint.secret());
    List<String> statuses = new ArrayList<>();
    rotated.json().path("secrets").forEach(s -> statuses.add(s.path("status").asString()));
    assertThat(statuses).containsExactlyInAnyOrder("ACTIVE", "RETIRING");
    rotated
        .json()
        .path("secrets")
        .forEach(s -> {
          if (s.path("status").asString().equals("RETIRING")) {
            assertThat(s.path("retiresAt").isNull()).isFalse();
          }
        });
    Response replay = webhooks.rotate(admin, endpoint.id(), key);
    assertThat(replay.headers().getFirst("Idempotent-Replayed")).isEqualTo("true");
    assertThat(replay.text()).doesNotContain(secret).doesNotContain("whsec_");
  }

  @Test
  void scopesAndLedgerRestrictionsApply() {
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, fixture.merchantId(), RECEIVER, "payment.captured");
    String reader = issueKey(Scope.LEDGER_READ);
    assertThat(webhooks.get(reader, "/v1/webhook-endpoints/" + endpoint.id()).status())
        .isEqualTo(200);
    assertThat(
            webhooks
                .create(
                    reader,
                    fixture.merchantId(),
                    UUID.randomUUID().toString(),
                    RECEIVER,
                    List.of("payment.captured"))
                .status())
        .isEqualTo(403);
    assertThat(webhooks.patch(reader, endpoint.id(), "{\"status\":\"DISABLED\"}").status())
        .isEqualTo(403);
    assertThat(webhooks.rotate(reader, endpoint.id(), UUID.randomUUID().toString()).status())
        .isEqualTo(403);
    assertThat(webhooks.test(reader, endpoint.id()).status()).isEqualTo(403);
    assertThat(webhooks.get(null, "/v1/webhook-endpoints/" + endpoint.id()).status())
        .isEqualTo(401);

    IssuedApiKey other =
        issueKeyForLedger(
            createLedger(admin, "USD").ledgerId(), Scope.LEDGER_READ, Scope.LEDGER_ADMIN);
    assertThat(webhooks.get(other.token(), "/v1/webhook-endpoints/" + endpoint.id()).status())
        .isEqualTo(404);
    assertThat(
            webhooks
                .get(other.token(), "/v1/merchants/" + fixture.merchantId() + "/webhook-endpoints")
                .status())
        .isEqualTo(404);
    assertThat(webhooks.test(other.token(), endpoint.id()).status()).isEqualTo(404);
    assertThat(
            webhooks
                .create(
                    other.token(),
                    fixture.merchantId(),
                    UUID.randomUUID().toString(),
                    RECEIVER,
                    List.of("payment.captured"))
                .status())
        .isEqualTo(404);
    assertThat(webhooks.get(admin, "/v1/webhook-endpoints/" + UUID.randomUUID()).status())
        .isEqualTo(404);
  }

  @Test
  void deliveriesArePagedNewestFirstAndFiltered() {
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, fixture.merchantId(), RECEIVER, "payment.captured");
    Set<String> created = new HashSet<>();
    for (int i = 0; i < 5; i++) {
      created.add(webhooks.test(admin, endpoint.id()).json().path("id").asString());
    }
    String path = "/v1/merchants/" + fixture.merchantId() + "/webhook-deliveries";
    Set<String> seen = new HashSet<>();
    String cursor = null;
    int pages = 0;
    do {
      Response page =
          webhooks.get(admin, path + "?limit=2" + (cursor == null ? "" : "&cursor=" + cursor));
      assertThat(page.status()).as(page.text()).isEqualTo(200);
      page.json()
          .path("deliveries")
          .forEach(d -> assertThat(seen.add(d.path("id").asString())).isTrue());
      cursor =
          page.json().path("nextCursor").isNull()
              ? null
              : page.json().path("nextCursor").asString();
      pages++;
    } while (cursor != null);
    assertThat(seen).isEqualTo(created);
    assertThat(pages).isEqualTo(3);
    assertThat(
            webhooks
                .get(admin, path + "?eventType=webhook.ping&status=PENDING")
                .json()
                .path("deliveries"))
        .hasSize(5);
    assertThat(webhooks.get(admin, path + "?eventType=payment.captured").json().path("deliveries"))
        .isEmpty();
    assertThat(webhooks.get(admin, path + "?status=NOPE").code()).isEqualTo("INVALID_PARAMETER");
    assertThat(webhooks.get(admin, path + "?cursor=garbage").code()).isEqualTo("INVALID_CURSOR");

    UUID one = UUID.fromString(created.iterator().next());
    Response detail = webhooks.delivery(admin, one);
    assertThat(detail.json().path("attempts")).isEmpty();
    assertThat(detail.json().path("payload").asString()).contains("\"type\":\"webhook.ping\"");
  }
}
