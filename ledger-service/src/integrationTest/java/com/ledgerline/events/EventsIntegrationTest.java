package com.ledgerline.events;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.activity.MerchantActivityService;
import com.ledgerline.activity.ProjectionHealth;
import com.ledgerline.consumer.EventDeserializer;
import com.ledgerline.outbox.TopicProvisioner;
import com.ledgerline.payments.PaymentsApiTest;
import java.nio.charset.StandardCharsets;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Duration;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.function.BooleanSupplier;
import org.apache.avro.specific.SpecificRecord;
import org.apache.kafka.clients.consumer.ConsumerConfig;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.common.TopicPartition;
import org.apache.kafka.common.header.Header;
import org.apache.kafka.common.serialization.ByteArrayDeserializer;
import org.apache.kafka.common.serialization.StringDeserializer;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Tag;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;

/**
 * Base of tests that run the application with event publication and consumption against a real
 * Kafka broker and Schema Registry. These tests use their own database of the test container, so
 * the relay and consumers see only the events these tests produce.
 */
@Tag("kafka")
public abstract class EventsIntegrationTest extends PaymentsApiTest {

  protected static final String EVENTS_DATABASE = "ledgerline_events";

  static {
    EventInfrastructure.start();
    try {
      createLedgerlineDatabase(EVENTS_DATABASE);
    } catch (SQLException e) {
      throw new IllegalStateException("could not create the events test database", e);
    }
    flywayFor(EVENTS_DATABASE, null).migrate();
  }

  @DynamicPropertySource
  static void eventProperties(DynamicPropertyRegistry registry) {
    registry.add(DATASOURCE_URL_OVERRIDE, () -> containerJdbcUrl(EVENTS_DATABASE));
    registry.add(EVENTS_OVERRIDE, () -> "true");
    registry.add("ledgerline.events.bootstrap-servers", EventInfrastructure::bootstrapServers);
    registry.add("ledgerline.events.schema-registry-url", EventInfrastructure::registryUrl);
    registry.add("ledgerline.events.relay.idle-poll", () -> "50ms");
    registry.add("ledgerline.events.relay.passive-poll", () -> "250ms");
    registry.add("ledgerline.events.relay.max-backoff", () -> "1s");
    registry.add("ledgerline.events.relay.delivery-timeout", () -> "8s");
    registry.add("ledgerline.events.consumers.retries", () -> "2");
    registry.add("ledgerline.events.consumers.initial-backoff", () -> "100ms");
    registry.add("ledgerline.events.consumers.max-backoff", () -> "400ms");
    registry.add("ledgerline.events.backlog-cache", () -> "0s");
    registry.add("ledgerline.webhooks.retry-delays", () -> "200ms,400ms,800ms,1600ms");
    registry.add("ledgerline.webhooks.retry-jitter", () -> "0");
    registry.add("ledgerline.webhooks.connect-timeout", () -> "500ms");
    registry.add("ledgerline.webhooks.request-timeout", () -> "1s");
    registry.add("ledgerline.webhooks.lease", () -> "3s");
    registry.add("ledgerline.webhooks.auto-disable-after", () -> "3");
    registry.add("ledgerline.webhooks.auto-disable-period", () -> "1ms");
    registry.add("ledgerline.webhooks.dispatcher.threads", () -> "3");
    registry.add("ledgerline.webhooks.dispatcher.poll-interval", () -> "50ms");
    registry.add("ledgerline.webhooks.dispatcher.maintenance-interval", () -> "200ms");
  }

  @Autowired protected TopicProvisioner topics;
  @Autowired protected EventDeserializer deserializer;
  @Autowired protected MerchantActivityService activity;

  @BeforeEach
  void provisionTopics() {
    topics.ensureTopics();
  }

  /** A record read back from a topic, with its value decoded through the consumers' reader. */
  public record Published(
      String topic,
      int partition,
      long offset,
      String key,
      byte[] value,
      SpecificRecord event,
      Map<String, String> headers) {}

  /** Every record currently on {@code topic}, in offset order per partition. */
  protected List<Published> readTopic(String topic) {
    Map<String, Object> props = new HashMap<>();
    props.put(ConsumerConfig.BOOTSTRAP_SERVERS_CONFIG, EventInfrastructure.bootstrapServers());
    props.put(ConsumerConfig.ENABLE_AUTO_COMMIT_CONFIG, false);
    List<Published> result = new ArrayList<>();
    try (KafkaConsumer<String, byte[]> consumer =
        new KafkaConsumer<>(props, new StringDeserializer(), new ByteArrayDeserializer())) {
      List<TopicPartition> partitions =
          consumer.partitionsFor(topic, Duration.ofSeconds(10)).stream()
              .map(p -> new TopicPartition(topic, p.partition()))
              .toList();
      consumer.assign(partitions);
      consumer.seekToBeginning(partitions);
      Map<TopicPartition, Long> ends = consumer.endOffsets(partitions, Duration.ofSeconds(10));
      long deadline = System.nanoTime() + Duration.ofSeconds(60).toNanos();
      while (ends.entrySet().stream().anyMatch(e -> consumer.position(e.getKey()) < e.getValue())) {
        assertThat(System.nanoTime()).as("reading %s timed out", topic).isLessThan(deadline);
        for (ConsumerRecord<String, byte[]> r : consumer.poll(Duration.ofMillis(500))) {
          Map<String, String> headers = new HashMap<>();
          for (Header h : r.headers()) {
            headers.put(h.key(), new String(h.value(), StandardCharsets.UTF_8));
          }
          SpecificRecord event = null;
          try {
            event = deserializer.read(r.topic(), r.value());
          } catch (RuntimeException unreadable) {
            event = null;
          }
          result.add(
              new Published(
                  r.topic(), r.partition(), r.offset(), r.key(), r.value(), event, headers));
        }
      }
    }
    return result;
  }

  /** Waits until every outbox row of the events database is published. */
  protected void awaitOutboxDrained(Duration timeout) {
    await(
        "outbox drained",
        timeout,
        () ->
            eventsCount("SELECT count(*) FROM ledger.outbox_events WHERE published_at IS NULL")
                == 0);
  }

  /**
   * Waits until the projection has applied every published event of the merchant's {@code payments}
   * payments, then requires it to agree with PostgreSQL.
   */
  protected ProjectionHealth awaitProjectionCaughtUp(UUID merchantId, int payments) {
    ProjectionHealth[] last = new ProjectionHealth[1];
    await(
        "projection caught up for merchant " + merchantId,
        Duration.ofSeconds(90),
        () -> {
          last[0] = activity.health(java.util.Optional.of(merchantId));
          return last[0].payments() == payments
              && last[0].lagging() == 0
              && last[0].unpublished() == 0;
        });
    assertThat(last[0].mismatches()).as("projection mismatches").isEmpty();
    assertThat(last[0].consistent()).isEqualTo(payments);
    return last[0];
  }

  protected static void await(String what, Duration timeout, BooleanSupplier condition) {
    long deadline = System.nanoTime() + timeout.toNanos();
    while (!condition.getAsBoolean()) {
      if (System.nanoTime() > deadline) {
        throw new AssertionError("timed out waiting for: " + what);
      }
      try {
        Thread.sleep(100);
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
        throw new AssertionError(e);
      }
    }
  }

  protected static Connection connectToEventsAsOwner() throws SQLException {
    return connectAsOwner(EVENTS_DATABASE);
  }

  /** Runs a counting query in the events database as the owner role. */
  protected static long eventsCount(String sql, Object... parameters) {
    try (Connection connection = connectToEventsAsOwner();
        PreparedStatement statement = connection.prepareStatement(sql)) {
      for (int i = 0; i < parameters.length; i++) {
        statement.setObject(i + 1, parameters[i]);
      }
      try (ResultSet rs = statement.executeQuery()) {
        rs.next();
        return rs.getLong(1);
      }
    } catch (SQLException e) {
      throw new IllegalStateException(e);
    }
  }

  protected static List<UUID> eventsUuids(String sql, Object... parameters) {
    try (Connection connection = connectToEventsAsOwner();
        PreparedStatement statement = connection.prepareStatement(sql)) {
      for (int i = 0; i < parameters.length; i++) {
        statement.setObject(i + 1, parameters[i]);
      }
      List<UUID> ids = new ArrayList<>();
      try (ResultSet rs = statement.executeQuery()) {
        while (rs.next()) {
          ids.add(rs.getObject(1, UUID.class));
        }
      }
      return ids;
    } catch (SQLException e) {
      throw new IllegalStateException(e);
    }
  }
}
