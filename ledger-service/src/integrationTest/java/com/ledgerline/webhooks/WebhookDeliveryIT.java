package com.ledgerline.webhooks;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.events.EventInfrastructure;
import com.ledgerline.events.EventsIntegrationTest;
import com.ledgerline.webhooks.WebhookReceiver.Received;
import com.ledgerline.webhooks.WebhookReceiver.Reply;
import com.ledgerline.webhooks.application.WebhookDispatcher;
import com.ledgerline.webhooks.domain.WebhookSignature;
import io.micrometer.core.instrument.MeterRegistry;
import java.nio.charset.StandardCharsets;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import tools.jackson.databind.JsonNode;

/**
 * Webhooks end to end: payment events consumed from Kafka fan out into deliveries, which the
 * dispatcher signs and sends to a receiver on the loopback interface, here allowlisted for plain
 * http.
 */
class WebhookDeliveryIT extends EventsIntegrationTest {

  private static final Duration WAIT = Duration.ofSeconds(60);

  @Autowired RecordingDispatchObserver observer;
  @Autowired WebhookDispatcher dispatcher;
  @Autowired MeterRegistry meters;

  private WebhookApi webhooks;
  private WebhookReceiver receiver;

  @BeforeEach
  void setUp() {
    webhooks = new WebhookApi(this::call);
    receiver = WebhookReceiver.start();
  }

  @AfterEach
  void tearDown() {
    receiver.close();
    assertThat(observer.sendsInsideTransaction())
        .as("webhook requests made while a database transaction was open")
        .isZero();
  }

  @Test
  void paymentEventsReachSubscribedEndpointsSignedAndOnlyThere() {
    PaymentFixture f = fixture(100, "0.30", null);
    WebhookApi.Endpoint captures =
        webhooks.register(
            admin,
            f.merchantId(),
            receiver.url("/captures"),
            "payment.captured",
            "refund.succeeded",
            "payment.partially_refunded");
    WebhookApi.Endpoint authorizations =
        webhooks.register(admin, f.merchantId(), receiver.url("/auths"), "payment.authorized");

    Response created =
        createPayment(
            UUID.randomUUID().toString(),
            cardPayment(f.merchantId(), "20.00", "tok_visa_ok", "AUTOMATIC"));
    assertThat(created.status()).as(created.text()).isEqualTo(201);
    UUID paymentId = id(created);
    awaitStatus(paymentId, "CAPTURED", WAIT);
    Response refund = refund(paymentId, UUID.randomUUID().toString(), "5.00");
    assertThat(refund.status()).as(refund.text()).isIn(201, 202);
    awaitRefund(id(refund), "SUCCEEDED", WAIT);

    await("three webhooks to /captures", WAIT, () -> receiver.received("/captures").size() >= 3);
    await("one webhook to /auths", WAIT, () -> receiver.received("/auths").size() >= 1);
    awaitSettled(captures.id());
    awaitSettled(authorizations.id());

    List<String> types = new ArrayList<>();
    for (Received r : receiver.received("/captures")) {
      verifySigned(r, captures.secret());
      types.add(r.header("Ledgerline-Event-Type"));
    }
    assertThat(types)
        .containsExactlyInAnyOrder(
            "payment.captured", "refund.succeeded", "payment.partially_refunded");
    assertThat(receiver.received("/auths"))
        .singleElement()
        .satisfies(r -> {
          verifySigned(r, authorizations.secret());
          assertThat(r.header("Ledgerline-Event-Type")).isEqualTo("payment.authorized");
        });
    assertThat(deliveryCount(captures.id())).isEqualTo(3);
    assertThat(deliveryCount(authorizations.id())).isEqualTo(1);
    JsonNode captured = bodyOfType(receiver.received("/captures"), "payment.captured");
    assertThat(captured.path("data").path("object").path("id").asString())
        .isEqualTo(paymentId.toString());
    assertThat(captured.path("data").path("object").path("amount").asString()).isEqualTo("20.00");
    assertThat(captured.path("data").path("object").path("fee").asString()).isEqualTo("0.50");
  }

  @Test
  void aFailingReceiverGetsTheSameBytesUntilItAccepts() {
    PaymentFixture f = fixture(0, "0.00", null);
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, f.merchantId(), receiver.url("/flaky"), "payment.captured");
    receiver.script("/flaky", Reply.status(500), Reply.status(503));
    UUID delivery = ping(endpoint.id());

    JsonNode done = awaitDelivery(delivery, "SUCCEEDED");
    assertThat(done.path("attemptCount").asInt()).isEqualTo(3);
    List<Integer> statuses = new ArrayList<>();
    done.path("attempts").forEach(a -> statuses.add(a.path("httpStatus").asInt()));
    assertThat(statuses).containsExactly(500, 503, 200);
    List<Received> received = receiver.received("/flaky");
    assertThat(received).hasSize(3);
    Set<String> bodies = new HashSet<>();
    for (Received r : received) {
      verifySigned(r, endpoint.secret());
      bodies.add(r.text());
      assertThat(r.header("Ledgerline-Delivery-Id")).isEqualTo(delivery.toString());
    }
    assertThat(bodies).containsExactly(done.path("payload").asString());
    Duration first = Duration.between(received.get(0).at(), received.get(1).at());
    assertThat(first).isGreaterThanOrEqualTo(Duration.ofMillis(150));
  }

  @Test
  void aSlowReceiverTimesOutAndIsRetried() {
    PaymentFixture f = fixture(0, "0.00", null);
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, f.merchantId(), receiver.url("/slow"), "payment.captured");
    receiver.script("/slow", Reply.slow(2_500));
    JsonNode done = awaitDelivery(ping(endpoint.id()), "SUCCEEDED");
    assertThat(done.path("attempts").get(0).path("errorClass").asString()).isEqualTo("TIMEOUT");
    assertThat(done.path("attempts").get(0).path("latencyMs").asInt()).isBetween(900, 2_400);
    assertThat(done.path("attempts").get(1).path("httpStatus").asInt()).isEqualTo(200);
  }

  @Test
  void aReceiverThatIsDownIsRetriedUntilItIsBack() {
    PaymentFixture f = fixture(0, "0.00", null);
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, f.merchantId(), receiver.url("/down"), "payment.captured");
    receiver.stop();
    UUID delivery = ping(endpoint.id());
    await(
        "two refused attempts",
        WAIT,
        () -> webhooks.delivery(admin, delivery).json().path("attemptCount").asInt() >= 2);
    receiver.restart();
    JsonNode done = awaitDelivery(delivery, "SUCCEEDED");
    assertThat(done.path("attempts").get(0).path("errorClass").asString())
        .isEqualTo("CONNECTION_REFUSED");
    assertThat(receiver.received("/down")).hasSize(1);
  }

  @Test
  void goneDisablesTheEndpoint() {
    PaymentFixture f = fixture(0, "0.00", null);
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, f.merchantId(), receiver.url("/gone"), "payment.captured");
    receiver.script("/gone", Reply.status(410));
    UUID delivery = ping(endpoint.id());
    JsonNode failed = awaitDelivery(delivery, "FAILED");
    assertThat(failed.path("attemptCount").asInt()).isEqualTo(1);
    assertThat(failed.path("lastHttpStatus").asInt()).isEqualTo(410);
    JsonNode disabled = webhooks.get(admin, "/v1/webhook-endpoints/" + endpoint.id()).json();
    assertThat(disabled.path("status").asString()).isEqualTo("DISABLED");
    assertThat(disabled.path("disabledReason").asString()).isEqualTo("GONE");
  }

  @Test
  void consecutiveFailuresDisableTheEndpointAndStopItsDeliveries() {
    PaymentFixture f = fixture(0, "0.00", null);
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, f.merchantId(), receiver.url("/broken"), "payment.captured");
    for (int i = 0; i < 40; i++) {
      receiver.script("/broken", Reply.status(500));
    }
    List<UUID> deliveries = new ArrayList<>();
    for (int i = 0; i < 4; i++) {
      deliveries.add(ping(endpoint.id()));
    }
    await(
        "endpoint disabled",
        WAIT,
        () ->
            webhooks
                .get(admin, "/v1/webhook-endpoints/" + endpoint.id())
                .json()
                .path("status")
                .asString()
                .equals("DISABLED"));
    JsonNode disabled = webhooks.get(admin, "/v1/webhook-endpoints/" + endpoint.id()).json();
    assertThat(disabled.path("disabledReason").asString()).isEqualTo("FAILING");
    awaitSettled(endpoint.id());
    int failed = 0;
    for (UUID d : deliveries) {
      String status = webhooks.delivery(admin, d).json().path("status").asString();
      assertThat(status).isIn("FAILED", "CANCELED");
      failed += status.equals("FAILED") ? 1 : 0;
    }
    assertThat(failed).isGreaterThanOrEqualTo(3);
    int sent = receiver.received("/broken").size();
    sleep(Duration.ofSeconds(2));
    assertThat(receiver.received("/broken")).as("no request after disabling").hasSize(sent);
  }

  @Test
  void aWorkerStoppingAfterTheRequestLeadsToOneRepeatedSendAndNoCorruption() {
    PaymentFixture f = fixture(0, "0.00", null);
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, f.merchantId(), receiver.url("/crash"), "payment.captured");
    double expiredBefore = counter("ledger.webhooks.lease.expirations");
    observer.stopNextSendTo(endpoint.id());
    UUID delivery = ping(endpoint.id());

    JsonNode done = awaitDelivery(delivery, "SUCCEEDED");
    List<Received> received = receiver.received("/crash");
    assertThat(received).hasSize(2);
    assertThat(received.get(0).header("Ledgerline-Event-Id"))
        .isEqualTo(received.get(1).header("Ledgerline-Event-Id"));
    assertThat(received.get(0).text()).isEqualTo(received.get(1).text());
    assertThat(Duration.between(received.get(0).at(), received.get(1).at()))
        .as("the repeat waits for the lease to expire")
        .isGreaterThanOrEqualTo(Duration.ofMillis(2_500));
    assertThat(done.path("attemptCount").asInt()).isEqualTo(2);
    assertThat(done.path("attempts").get(0).path("finishedAt").isNull())
        .as("the abandoned attempt stays unfinished")
        .isTrue();
    assertThat(done.path("attempts").get(1).path("httpStatus").asInt()).isEqualTo(200);
    assertThat(counter("ledger.webhooks.lease.expirations")).isGreaterThan(expiredBefore);
  }

  @Test
  void aDeliveryWhoseOutcomeIsNeverRecordedStopsAtItsAttemptCap() {
    PaymentFixture f = fixture(0, "0.00", null);
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, f.merchantId(), receiver.url("/unrecorded"), "payment.captured");
    double exhaustedBefore = counter("ledger.webhooks.attempts.exhausted.unrecorded");
    observer.stopEverySendTo(endpoint.id());
    UUID delivery;
    JsonNode failed;
    try {
      delivery = ping(endpoint.id());
      failed = awaitDelivery(delivery, "FAILED");
      sleep(Duration.ofSeconds(4));
    } finally {
      observer.resume(endpoint.id());
    }

    int cap = failed.path("maxAttempts").asInt();
    assertThat(cap).isEqualTo(5);
    assertThat(receiver.received("/unrecorded"))
        .as("one request per attempt of the cycle, none after the cap")
        .hasSize(cap);
    assertThat(failed.path("lastErrorClass").asString()).isEqualTo("ATTEMPTS_EXHAUSTED_UNRECORDED");
    assertThat(failed.path("attemptCount").asInt()).isEqualTo(cap);
    assertThat(failed.path("attempts")).hasSize(cap);
    assertThat(webhooks.delivery(admin, delivery).json().path("status").asString())
        .isEqualTo("FAILED");
    assertThat(counter("ledger.webhooks.attempts.exhausted.unrecorded"))
        .isEqualTo(exhaustedBefore + 1);

    Response run = post("/v1/ledgers/" + f.ledger().ledgerId() + "/verification-runs", admin, null);
    assertThat(run.status()).as(run.text()).isEqualTo(201);
    List<String> unrecorded = new ArrayList<>();
    for (JsonNode w : run.json().path("warnings")) {
      if (w.path("check").asString().equals("webhook_delivery_unrecorded")) {
        unrecorded.add(
            w.path("detail").path("deliveryId").asString() + ":" + w.path("severity").asString());
      }
    }
    assertThat(unrecorded).containsExactly(delivery + ":CRITICAL");
  }

  @Test
  void paymentsSucceedDuringABrokerOutageAndWebhooksFollowAfterIt() {
    awaitOutboxDrained(WAIT);
    PaymentFixture f = fixture(0, "0.00", null);
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, f.merchantId(), receiver.url("/outage"), "payment.captured");
    EventInfrastructure.pauseKafka();
    UUID paymentId;
    try {
      Response created =
          createPayment(
              UUID.randomUUID().toString(),
              cardPayment(f.merchantId(), "7.00", "tok_visa_ok", "AUTOMATIC"));
      assertThat(created.status()).as(created.text()).isEqualTo(201);
      paymentId = id(created);
      awaitStatus(paymentId, "CAPTURED", WAIT);
      sleep(Duration.ofSeconds(1));
      assertThat(receiver.received("/outage")).isEmpty();
    } finally {
      EventInfrastructure.resumeKafka();
    }
    await(
        "webhook after the outage",
        Duration.ofSeconds(120),
        () -> !receiver.received("/outage").isEmpty());
    JsonNode body = json.readTree(receiver.received("/outage").getFirst().body());
    assertThat(body.path("data").path("object").path("id").asString())
        .isEqualTo(paymentId.toString());
  }

  @Test
  void severalDispatchersSendEachDeliveryOnce() throws Exception {
    PaymentFixture f = fixture(0, "0.00", null);
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, f.merchantId(), receiver.url("/many"), "payment.captured");
    receiver.delayEveryReply(20);
    double expiredBefore = counter("ledger.webhooks.lease.expirations");
    AtomicBoolean running = new AtomicBoolean(true);
    ExecutorService extra = Executors.newFixedThreadPool(3);
    for (int i = 0; i < 3; i++) {
      extra.execute(() -> {
        while (running.get()) {
          if (dispatcher.dispatchBatch() == 0) {
            sleep(Duration.ofMillis(10));
          }
        }
      });
    }
    try {
      List<UUID> deliveries = new ArrayList<>();
      for (int i = 0; i < 40; i++) {
        deliveries.add(ping(endpoint.id()));
      }
      await("all 40 received", WAIT, () -> receiver.received("/many").size() >= 40);
      awaitSettled(endpoint.id());
    } finally {
      running.set(false);
      extra.shutdown();
      extra.awaitTermination(30, TimeUnit.SECONDS);
    }
    Map<String, Integer> perEvent = new HashMap<>();
    for (Received r : receiver.received("/many")) {
      perEvent.merge(r.header("Ledgerline-Event-Id"), 1, Integer::sum);
    }
    assertThat(perEvent).hasSize(40);
    assertThat(perEvent.values()).allMatch(n -> n == 1);
    assertThat(counter("ledger.webhooks.lease.expirations")).isEqualTo(expiredBefore);
  }

  @Test
  void rotatingTheSecretDuringDispatchKeepsEverySignatureVerifiable() {
    PaymentFixture f = fixture(0, "0.00", null);
    WebhookApi.Endpoint endpoint =
        webhooks.register(admin, f.merchantId(), receiver.url("/rotate"), "payment.captured");
    receiver.delayEveryReply(100);
    for (int i = 0; i < 20; i++) {
      ping(endpoint.id());
    }
    await("first webhooks", WAIT, () -> receiver.received("/rotate").size() >= 3);
    Response rotated = webhooks.rotate(admin, endpoint.id(), UUID.randomUUID().toString());
    assertThat(rotated.status()).as(rotated.text()).isEqualTo(201);
    String newSecret = rotated.json().path("secret").asString();
    for (int i = 0; i < 5; i++) {
      ping(endpoint.id());
    }
    await("all webhooks", WAIT, () -> receiver.received("/rotate").size() >= 25);
    awaitSettled(endpoint.id());
    int dual = 0;
    for (Received r : receiver.received("/rotate")) {
      String header = r.header(WebhookSignature.HEADER);
      boolean old = verifies(r, endpoint.secret());
      boolean fresh = verifies(r, newSecret);
      assertThat(old || fresh).as(header).isTrue();
      if (header.split(",v1=").length == 3) {
        dual++;
        assertThat(old && fresh).isTrue();
      }
    }
    assertThat(dual).isGreaterThanOrEqualTo(5);
  }

  private UUID ping(UUID endpointId) {
    Response ping = webhooks.test(admin, endpointId);
    assertThat(ping.status()).as(ping.text()).isEqualTo(202);
    return UUID.fromString(ping.json().path("id").asString());
  }

  private JsonNode awaitDelivery(UUID deliveryId, String status) {
    JsonNode[] last = new JsonNode[1];
    await(
        "delivery " + deliveryId + " " + status,
        WAIT,
        () -> {
          last[0] = webhooks.delivery(admin, deliveryId).json();
          return last[0].path("status").asString().equals(status);
        });
    return last[0];
  }

  private void awaitSettled(UUID endpointId) {
    await(
        "deliveries of " + endpointId + " settled",
        WAIT,
        () ->
            eventsCount(
                    "SELECT count(*) FROM ledger.webhook_deliveries WHERE endpoint_id = ?"
                        + " AND status IN ('PENDING', 'DELIVERING')",
                    endpointId)
                == 0);
  }

  private static long deliveryCount(UUID endpointId) {
    return eventsCount(
        "SELECT count(*) FROM ledger.webhook_deliveries WHERE endpoint_id = ?", endpointId);
  }

  private void verifySigned(Received r, String secret) {
    assertThat(verifies(r, secret)).as("signature of %s", r.text()).isTrue();
    String eventId = r.header("Ledgerline-Event-Id");
    JsonNode body = json.readTree(r.body());
    assertThat(body.path("id").asString()).isEqualTo(eventId);
    assertThat(body.path("type").asString()).isEqualTo(r.header("Ledgerline-Event-Type"));
    WebhookContract.assertValid(r.header("Ledgerline-Event-Type"), r.text());
    try (var connection = connectToEventsAsOwner();
        PreparedStatement query =
            connection.prepareStatement(
                "SELECT payload FROM ledger.webhook_deliveries WHERE id = ?")) {
      query.setObject(1, UUID.fromString(r.header("Ledgerline-Delivery-Id")));
      try (ResultSet rs = query.executeQuery()) {
        assertThat(rs.next()).isTrue();
        assertThat(rs.getString(1).getBytes(StandardCharsets.UTF_8)).isEqualTo(r.body());
      }
    } catch (java.sql.SQLException e) {
      throw new IllegalStateException(e);
    }
  }

  private static boolean verifies(Received r, String secret) {
    return WebhookSignature.verify(
        r.header(WebhookSignature.HEADER),
        r.body(),
        secret.getBytes(StandardCharsets.UTF_8),
        Instant.now(),
        Duration.ofMinutes(5));
  }

  private JsonNode bodyOfType(List<Received> received, String type) {
    return received.stream()
        .filter(r -> type.equals(r.header("Ledgerline-Event-Type")))
        .map(r -> json.readTree(r.body()))
        .findFirst()
        .orElseThrow();
  }

  private double counter(String name) {
    var counter = meters.find(name).counter();
    return counter == null ? 0 : counter.count();
  }

  private static void sleep(Duration duration) {
    try {
      Thread.sleep(duration.toMillis());
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
    }
  }
}
