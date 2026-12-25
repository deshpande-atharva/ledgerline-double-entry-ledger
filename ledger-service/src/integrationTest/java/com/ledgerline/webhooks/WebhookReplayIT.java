package com.ledgerline.webhooks;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.consumer.ConsumerContainers;
import com.ledgerline.consumer.EventHandler;
import com.ledgerline.consumer.IncomingEvent;
import com.ledgerline.events.EventInfrastructure;
import com.ledgerline.events.EventsIntegrationTest;
import com.ledgerline.outbox.EventTopics;
import com.ledgerline.webhooks.application.WebhookFanout;
import java.time.Duration;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.atomic.AtomicInteger;
import java.util.stream.Collectors;
import org.apache.kafka.clients.admin.Admin;
import org.apache.kafka.clients.admin.AdminClientConfig;
import org.apache.kafka.clients.admin.OffsetSpec;
import org.apache.kafka.clients.consumer.OffsetAndMetadata;
import org.apache.kafka.common.TopicPartition;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.kafka.listener.ConcurrentMessageListenerContainer;

/** Replaying the payments topic from the beginning never creates a second webhook delivery. */
class WebhookReplayIT extends EventsIntegrationTest {

  private static final Duration WAIT = Duration.ofSeconds(90);

  @Autowired ConsumerContainers containers;
  @Autowired WebhookFanout fanout;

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
  }

  @Test
  void replayingTheTopicUnderANewInboxNameCreatesNoDuplicateDeliveries() throws Exception {
    UUID endpointId = paymentsWithDeliveries();
    Map<String, Long> before = deliveriesByEvent(endpointId);

    AtomicInteger applied = new AtomicInteger();
    replay(
        "webhooks-replay-" + UUID.randomUUID(),
        new EventHandler() {
          @Override
          public String consumerName() {
            return "webhooks-replay-" + UUID.nameUUIDFromBytes(endpointId.toString().getBytes());
          }

          @Override
          public void apply(IncomingEvent event) {
            applied.incrementAndGet();
            fanout.apply(event);
          }
        });

    assertThat(applied.get()).as("events re-applied by the replay").isGreaterThanOrEqualTo(4);
    assertThat(deliveriesByEvent(endpointId)).isEqualTo(before);
    assertThat(before.values()).allMatch(n -> n == 1);
  }

  @Test
  void replayingTheTopicUnderTheLiveInboxNameIsSkippedByTheInbox() throws Exception {
    UUID endpointId = paymentsWithDeliveries();
    Map<String, Long> before = deliveriesByEvent(endpointId);
    long inboxBefore =
        eventsCount(
            "SELECT count(*) FROM ledger.consumed_events WHERE consumer_name = ?",
            WebhookFanout.CONSUMER_NAME);

    replay("webhooks-replay-" + UUID.randomUUID(), fanout);

    assertThat(deliveriesByEvent(endpointId)).isEqualTo(before);
    assertThat(
            eventsCount(
                "SELECT count(*) FROM ledger.consumed_events WHERE consumer_name = ?",
                WebhookFanout.CONSUMER_NAME))
        .isEqualTo(inboxBefore);
  }

  private UUID paymentsWithDeliveries() {
    PaymentFixture f = fixture(0, "0.00", null);
    WebhookApi.Endpoint endpoint =
        webhooks.register(
            admin,
            f.merchantId(),
            receiver.url("/replay"),
            "payment.authorized",
            "payment.captured",
            "refund.succeeded",
            "payment.refunded");
    for (int i = 0; i < 2; i++) {
      Response created =
          createPayment(
              UUID.randomUUID().toString(),
              cardPayment(f.merchantId(), "3.00", "tok_visa_ok", "AUTOMATIC"));
      assertThat(created.status()).as(created.text()).isEqualTo(201);
      UUID paymentId = id(created);
      awaitStatus(paymentId, "CAPTURED", WAIT);
      Response refund = refund(paymentId, UUID.randomUUID().toString(), "3.00");
      assertThat(refund.status()).as(refund.text()).isIn(201, 202);
      awaitRefund(id(refund), "SUCCEEDED", WAIT);
    }
    awaitOutboxDrained(WAIT);
    await(
        "eight deliveries",
        WAIT,
        () ->
            eventsCount(
                    "SELECT count(*) FROM ledger.webhook_deliveries WHERE endpoint_id = ?",
                    endpoint.id())
                == 8);
    return endpoint.id();
  }

  private void replay(String groupId, EventHandler handler) throws Exception {
    ConcurrentMessageListenerContainer<byte[], byte[]> container =
        containers.create(handler, groupId, List.of(EventTopics.PAYMENTS), 1);
    container.start();
    try (Admin admin =
        Admin.create(
            Map.of(
                AdminClientConfig.BOOTSTRAP_SERVERS_CONFIG,
                EventInfrastructure.bootstrapServers()))) {
      Map<TopicPartition, Long> end = endOffsets(admin);
      await(
          "replay group caught up",
          WAIT,
          () -> {
            Map<TopicPartition, OffsetAndMetadata> committed = committed(admin, groupId);
            return end.entrySet().stream()
                .allMatch(e ->
                    e.getValue() == 0
                        || (committed.get(e.getKey()) != null
                            && committed.get(e.getKey()).offset() >= e.getValue()));
          });
    } finally {
      container.stop();
    }
  }

  private static Map<TopicPartition, Long> endOffsets(Admin admin) throws Exception {
    var partitions =
        admin
            .describeTopics(List.of(EventTopics.PAYMENTS))
            .allTopicNames()
            .get()
            .get(EventTopics.PAYMENTS)
            .partitions();
    Map<TopicPartition, OffsetSpec> request =
        partitions.stream()
            .collect(
                Collectors.toMap(
                    p -> new TopicPartition(EventTopics.PAYMENTS, p.partition()),
                    p -> OffsetSpec.latest()));
    return admin.listOffsets(request).all().get().entrySet().stream()
        .collect(Collectors.toMap(Map.Entry::getKey, e -> e.getValue().offset()));
  }

  private static Map<TopicPartition, OffsetAndMetadata> committed(Admin admin, String groupId) {
    try {
      return admin.listConsumerGroupOffsets(groupId).partitionsToOffsetAndMetadata().get();
    } catch (Exception e) {
      return Map.of();
    }
  }

  private static Map<String, Long> deliveriesByEvent(UUID endpointId) {
    return eventsUuids(
            "SELECT event_id FROM ledger.webhook_deliveries WHERE endpoint_id = ?", endpointId)
        .stream()
        .collect(Collectors.groupingBy(UUID::toString, Collectors.counting()));
  }
}
