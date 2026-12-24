package com.ledgerline.consumer;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.events.EventInfrastructure;
import com.ledgerline.events.EventsIntegrationTest;
import com.ledgerline.events.v1.PaymentStatusChanged;
import com.ledgerline.outbox.EventTopics;
import io.micrometer.core.instrument.MeterRegistry;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;
import java.util.concurrent.atomic.AtomicInteger;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.apache.kafka.clients.producer.ProducerConfig;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.apache.kafka.common.serialization.ByteArraySerializer;
import org.apache.kafka.common.serialization.StringSerializer;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.kafka.listener.ConcurrentMessageListenerContainer;
import tools.jackson.databind.JsonNode;

class ConsumerFailureIT extends EventsIntegrationTest {

  @Autowired ConsumerContainers containers;
  @Autowired MeterRegistry meters;

  private final List<ConcurrentMessageListenerContainer<byte[], byte[]>> started =
      new ArrayList<>();

  @AfterEach
  void stopContainers() {
    started.forEach(c -> c.stop());
  }

  @Test
  void aConsumerStoppedBetweenItsCommitAndItsOffsetCommitAppliesTheRedeliveryOnce()
      throws Exception {
    PaymentFixture f = fixture(100, "0.00", "500.00");
    UUID payment =
        id(createPayment(key(), walletPayment(f.merchantId(), "5.00", f.wallet(), "AUTOMATIC")));
    awaitOutboxDrained(Duration.ofSeconds(60));
    UUID target = paymentEvents(payment).get(0);

    CountingHandler handler = new CountingHandler(consumerName("it-crash"));
    handler.crashAfterCommitOf(target);
    String group = "it-crash-" + UUID.randomUUID();
    ConcurrentMessageListenerContainer<byte[], byte[]> first = start(handler, group);
    assertThat(handler.crashed.await(60, TimeUnit.SECONDS)).isTrue();
    CompletableFuture<Void> stopping = CompletableFuture.runAsync(first::stop);
    handler.releaseCrash.countDown();
    stopping.get(60, TimeUnit.SECONDS);
    assertThat(handler.committed().get(target)).hasValue(1);

    double duplicatesBefore = outcomes(handler, "DUPLICATE");
    start(handler, group);
    Set<UUID> expected = new HashSet<>(publishedPaymentEvents());
    await(
        "every payment event applied",
        Duration.ofSeconds(90),
        () -> handler.committed().keySet().containsAll(expected));
    assertThat(outcomes(handler, "DUPLICATE")).isGreaterThan(duplicatesBefore);
    assertAppliedOnce(handler);
    assertThat(
            eventsCount(
                "SELECT count(*) FROM ledger.consumed_events WHERE consumer_name = ? AND event_id = ?",
                handler.consumerName(),
                target))
        .isEqualTo(1);
  }

  @Test
  void aRecordTheHandlerCannotApplyGoesToTheDeadLetterTopicAndIsReplayedOnceAfterTheFix() {
    PaymentFixture f = fixture(100, "0.00", "500.00");
    PaymentFixture brokenMerchant = fixture(100, "0.00", "500.00");
    CountingHandler handler = new CountingHandler(consumerName("it-dlt"));
    AtomicBoolean defective = new AtomicBoolean(true);
    String broken = brokenMerchant.merchantId().toString();
    handler.failWhile(e ->
        defective.get()
            && e.event() instanceof PaymentStatusChanged p
            && p.getMerchantId().equals(broken));
    start(handler, "it-dlt-" + UUID.randomUUID());
    await(
        "consumer caught up",
        Duration.ofSeconds(90),
        () -> handler.committed().keySet().containsAll(publishedPaymentEvents()));

    UUID healthy =
        id(createPayment(key(), walletPayment(f.merchantId(), "2.00", f.wallet(), "AUTOMATIC")));
    double deadLettersBefore = deadLetters();
    UUID payment =
        id(
            createPayment(
                key(),
                walletPayment(
                    brokenMerchant.merchantId(), "3.00", brokenMerchant.wallet(), "AUTOMATIC")));
    awaitOutboxDrained(Duration.ofSeconds(60));
    List<UUID> events = paymentEvents(payment);
    assertThat(events).hasSizeGreaterThanOrEqualTo(2);

    await("dead-lettered", Duration.ofSeconds(60), () -> deadLetters() > deadLettersBefore);
    await(
        "healthy payment applied",
        Duration.ofSeconds(60),
        () -> handler.committed().keySet().containsAll(paymentEvents(healthy)));
    assertThat(events).noneMatch(handler.committed()::containsKey);
    await(
        "successors parked",
        Duration.ofSeconds(30),
        () ->
            eventsCount(
                    "SELECT count(*) FROM ledger.parked_events WHERE consumer_name = ?",
                    handler.consumerName())
                == events.size() - 1);

    JsonNode record = deadLetterOf(events.get(0));
    assertThat(record.path("failure").asString()).contains("handler defect");
    assertThat(record.path("replayed").asBoolean()).isFalse();

    defective.set(false);
    String replay =
        "{\"topic\":\"%s\",\"partition\":%d,\"fromOffset\":%d,\"toOffset\":%d}"
            .formatted(
                EventTopics.PAYMENTS,
                record.path("partition").asInt(),
                record.path("offset").asLong(),
                record.path("offset").asLong());
    Response replayed = post("/v1/admin/dead-letter-replays", admin, replay);
    assertThat(replayed.status()).as(replayed.text()).isEqualTo(200);
    assertThat(replayed.json().path("replayed").size()).isEqualTo(1);

    await(
        "replayed event and its parked successors applied",
        Duration.ofSeconds(60),
        () -> handler.committed().keySet().containsAll(events));
    Response again = post("/v1/admin/dead-letter-replays", admin, replay);
    assertThat(again.json().path("replayed").size()).isZero();
    assertThat(again.json().path("skipped").size()).isEqualTo(1);
    assertThat(deadLetterOf(events.get(0)).path("replayed").asBoolean()).isTrue();
    assertAppliedOnce(handler);
    awaitProjectionCaughtUp(f.merchantId(), 1);
    awaitProjectionCaughtUp(brokenMerchant.merchantId(), 1);
  }

  @Test
  void anUnreadableRecordIsDeadLetteredAtOnceAndConsumptionContinues() {
    PaymentFixture f = fixture(100, "0.00", "500.00");
    String poisonId = UUID.randomUUID().toString();
    try (KafkaProducer<String, byte[]> producer =
        new KafkaProducer<>(
            Map.of(ProducerConfig.BOOTSTRAP_SERVERS_CONFIG, EventInfrastructure.bootstrapServers()),
            new StringSerializer(),
            new ByteArraySerializer())) {
      ProducerRecord<String, byte[]> poison =
          new ProducerRecord<>(
              EventTopics.PAYMENTS,
              UUID.randomUUID().toString(),
              "not an event".getBytes(StandardCharsets.UTF_8));
      poison.headers().add("ledgerline-event-id", poisonId.getBytes(StandardCharsets.UTF_8));
      producer.send(poison).get(30, TimeUnit.SECONDS);
    } catch (Exception e) {
      throw new AssertionError(e);
    }
    UUID after =
        id(createPayment(key(), walletPayment(f.merchantId(), "4.00", f.wallet(), "AUTOMATIC")));
    awaitProjectionCaughtUp(f.merchantId(), 1);
    assertThat(after).isNotNull();
    await(
        "poison record dead-lettered",
        Duration.ofSeconds(30),
        () ->
            deadLetterList().stream().anyMatch(r -> poisonId.equals(r.path("eventId").asString())));
    JsonNode record =
        deadLetterList().stream()
            .filter(r -> poisonId.equals(r.path("eventId").asString()))
            .findFirst()
            .orElseThrow();
    assertThat(record.path("failure").asString()).isNotBlank();
  }

  @Test
  void aRebalanceMidStreamNeitherLosesNorRepeatsAnEffect() throws Exception {
    PaymentFixture f = fixture(100, "0.00", "500.00");
    CountingHandler handler = new CountingHandler(consumerName("it-rebalance"));
    String group = "it-rebalance-" + UUID.randomUUID();
    ConcurrentMessageListenerContainer<byte[], byte[]> first = start(handler, group);
    List<UUID> payments = new ArrayList<>();
    for (int i = 0; i < 6; i++) {
      payments.add(
          id(createPayment(key(), walletPayment(f.merchantId(), "2.00", f.wallet(), "AUTOMATIC"))));
    }
    start(handler, group);
    for (int i = 0; i < 6; i++) {
      payments.add(
          id(createPayment(key(), walletPayment(f.merchantId(), "2.00", f.wallet(), "AUTOMATIC"))));
    }
    first.stop();
    for (int i = 0; i < 6; i++) {
      payments.add(
          id(createPayment(key(), walletPayment(f.merchantId(), "2.00", f.wallet(), "AUTOMATIC"))));
    }
    awaitOutboxDrained(Duration.ofSeconds(60));
    Set<UUID> expected = new HashSet<>(publishedPaymentEvents());
    await(
        "every payment event applied after the rebalances",
        Duration.ofSeconds(90),
        () -> handler.committed().keySet().containsAll(expected));
    assertAppliedOnce(handler);
    for (UUID payment : payments) {
      assertThat(handler.committed().keySet()).containsAll(paymentEvents(payment));
    }
    awaitProjectionCaughtUp(f.merchantId(), payments.size());
  }

  private ConcurrentMessageListenerContainer<byte[], byte[]> start(
      CountingHandler handler, String group) {
    ConcurrentMessageListenerContainer<byte[], byte[]> container =
        containers.create(handler, group, List.of(EventTopics.PAYMENTS), 1);
    started.add(container);
    container.start();
    return container;
  }

  private static void assertAppliedOnce(CountingHandler handler) {
    Map<UUID, AtomicInteger> committed = handler.committed();
    assertThat(committed.values()).as("commits per event").allMatch(n -> n.get() == 1);
    assertThat(
            eventsCount(
                "SELECT count(*) FROM ledger.consumed_events WHERE consumer_name = ?",
                handler.consumerName()))
        .isGreaterThanOrEqualTo(committed.size());
  }

  private static List<UUID> paymentEvents(UUID payment) {
    return eventsUuids(
        "SELECT id FROM ledger.outbox_events WHERE aggregate_id = ? ORDER BY aggregate_version",
        payment);
  }

  private static List<UUID> publishedPaymentEvents() {
    return eventsUuids(
        "SELECT id FROM ledger.outbox_events WHERE topic = ? AND published_at IS NOT NULL",
        EventTopics.PAYMENTS);
  }

  private List<JsonNode> deadLetterList() {
    Response list =
        get("/v1/admin/dead-letters?topic=" + EventTopics.PAYMENTS + "&limit=500", admin);
    assertThat(list.status()).as(list.text()).isEqualTo(200);
    List<JsonNode> records = new ArrayList<>();
    list.json().path("records").forEach(records::add);
    return records;
  }

  private JsonNode deadLetterOf(UUID eventId) {
    return deadLetterList().stream()
        .filter(r -> eventId.toString().equals(r.path("eventId").asString()))
        .findFirst()
        .orElseThrow(() -> new AssertionError("no dead letter for " + eventId));
  }

  private double outcomes(CountingHandler handler, String outcome) {
    return meters
        .find("ledger.consumer.events")
        .tag("consumer", handler.consumerName())
        .tag("outcome", outcome)
        .counters()
        .stream()
        .mapToDouble(c -> c.count())
        .sum();
  }

  private double deadLetters() {
    return meters.find("ledger.consumer.dead.letters").counters().stream()
        .mapToDouble(c -> c.count())
        .sum();
  }

  private static String consumerName(String prefix) {
    return prefix + "-" + UUID.randomUUID().toString().substring(0, 8);
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
