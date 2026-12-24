package com.ledgerline.consumer;

import com.ledgerline.outbox.EventSettings;
import com.ledgerline.outbox.EventTopics;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import org.apache.kafka.clients.consumer.ConsumerConfig;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.apache.kafka.common.KafkaException;
import org.apache.kafka.common.TopicPartition;
import org.apache.kafka.common.header.Header;
import org.apache.kafka.common.header.internals.RecordHeaders;
import org.apache.kafka.common.serialization.ByteArrayDeserializer;
import org.springframework.stereotype.Service;

/**
 * Lists dead-lettered records and republishes them to their original topic after the cause was
 * fixed. A record is republished with its original key, value and headers, without the failure
 * headers the dead-letter publisher added. Each record is replayed once: the replay is recorded
 * after Kafka acknowledged it, and a recorded record is skipped. A crash between the two
 * republishes the record again on the next replay, which consumers deduplicate by event id.
 */
@Service
public class DeadLetterService {

  static final String REPLAYED_FROM_HEADER = "ledgerline-replayed-from";
  private static final String EVENT_ID_HEADER = "ledgerline-event-id";
  private static final String DLT_HEADER_PREFIX = "kafka_dlt-";
  private static final Duration POLL = Duration.ofMillis(500);

  /** A record on a dead-letter topic. */
  public record DeadLetter(
      String topic,
      int partition,
      long offset,
      Instant timestamp,
      Optional<String> eventId,
      Optional<String> eventType,
      Optional<String> failure,
      boolean replayed) {}

  /** The outcome of one replay request. */
  public record ReplayResult(UUID replayId, List<Long> replayed, List<Long> skipped) {}

  private final EventSettings settings;
  private final ConsumerContainers containers;
  private final DeadLetterRepository repository;

  DeadLetterService(
      EventSettings settings, ConsumerContainers containers, DeadLetterRepository repository) {
    this.settings = settings;
    this.containers = containers;
    this.repository = repository;
  }

  /** Up to {@code limit} records of the dead-letter topic of {@code topic}, oldest first. */
  public List<DeadLetter> list(String topic, int limit) {
    String dlt = deadLetterTopic(topic);
    try {
      return read(dlt, limit);
    } catch (KafkaException e) {
      throw new BrokerUnavailableException("dead letters could not be read", e);
    }
  }

  private List<DeadLetter> read(String dlt, int limit) {
    List<DeadLetter> result = new ArrayList<>();
    try (KafkaConsumer<byte[], byte[]> consumer = consumer()) {
      List<TopicPartition> partitions =
          consumer.partitionsFor(dlt, Duration.ofSeconds(10)).stream()
              .map(p -> new TopicPartition(dlt, p.partition()))
              .toList();
      consumer.assign(partitions);
      consumer.seekToBeginning(partitions);
      Map<TopicPartition, Long> ends = consumer.endOffsets(partitions, Duration.ofSeconds(10));
      while (result.size() < limit && !reachedEnd(consumer, ends)) {
        for (ConsumerRecord<byte[], byte[]> r : consumer.poll(POLL)) {
          if (result.size() < limit) {
            result.add(
                new DeadLetter(
                    r.topic(),
                    r.partition(),
                    r.offset(),
                    Instant.ofEpochMilli(r.timestamp()),
                    header(r, EVENT_ID_HEADER),
                    header(r, "ledgerline-event-type"),
                    header(r, DLT_HEADER_PREFIX + "exception-message"),
                    repository.replayed(dlt, r.partition(), r.offset())));
          }
        }
      }
    }
    return result;
  }

  /**
   * Republishes the records of one partition of {@code topic}'s dead-letter topic with offsets from
   * {@code fromOffset} to {@code toOffset}, inclusive.
   */
  public ReplayResult replay(
      UUID principal, String topic, int partition, long fromOffset, long toOffset) {
    if (fromOffset < 0 || toOffset < fromOffset) {
      throw new IllegalArgumentException("offsets must satisfy 0 <= fromOffset <= toOffset");
    }
    String dlt = deadLetterTopic(topic);
    try {
      return replayRange(principal, topic, dlt, partition, fromOffset, toOffset);
    } catch (KafkaException e) {
      throw new BrokerUnavailableException("dead letters could not be replayed", e);
    }
  }

  private ReplayResult replayRange(
      UUID principal, String topic, String dlt, int partition, long fromOffset, long toOffset) {
    UUID replayId = UUID.randomUUID();
    List<Long> replayed = new ArrayList<>();
    List<Long> skipped = new ArrayList<>();
    TopicPartition tp = new TopicPartition(dlt, partition);
    try (KafkaConsumer<byte[], byte[]> consumer = consumer()) {
      consumer.assign(List.of(tp));
      consumer.seek(tp, fromOffset);
      long end = Math.min(toOffset + 1, consumer.endOffsets(List.of(tp)).get(tp));
      while (consumer.position(tp) < end) {
        for (ConsumerRecord<byte[], byte[]> r : consumer.poll(POLL)) {
          if (r.offset() < fromOffset || r.offset() > toOffset) {
            continue;
          }
          if (repository.replayed(dlt, partition, r.offset())) {
            skipped.add(r.offset());
            continue;
          }
          republish(topic, r);
          repository.record(
              dlt, partition, r.offset(), topic, header(r, EVENT_ID_HEADER), replayId, principal);
          replayed.add(r.offset());
        }
      }
    }
    return new ReplayResult(replayId, List.copyOf(replayed), List.copyOf(skipped));
  }

  private void republish(String topic, ConsumerRecord<byte[], byte[]> r) {
    RecordHeaders headers = new RecordHeaders();
    for (Header h : r.headers()) {
      if (!h.key().startsWith(DLT_HEADER_PREFIX)) {
        headers.add(h);
      }
    }
    headers.add(
        REPLAYED_FROM_HEADER,
        (r.topic() + ":" + r.partition() + ":" + r.offset()).getBytes(StandardCharsets.UTF_8));
    try {
      containers
          .deadLetterTemplate()
          .send(new ProducerRecord<>(topic, null, r.key(), r.value(), headers))
          .get(30, TimeUnit.SECONDS);
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new BrokerUnavailableException("interrupted while replaying a dead letter", e);
    } catch (ExecutionException | TimeoutException e) {
      throw new BrokerUnavailableException("dead letter could not be republished", e);
    }
  }

  private static String deadLetterTopic(String topic) {
    if (!EventTopics.ALL.contains(topic)) {
      throw new IllegalArgumentException("unknown event topic " + topic);
    }
    return EventTopics.deadLetter(topic);
  }

  private static boolean reachedEnd(
      KafkaConsumer<byte[], byte[]> consumer, Map<TopicPartition, Long> ends) {
    return ends.entrySet().stream().allMatch(e -> consumer.position(e.getKey()) >= e.getValue());
  }

  private static Optional<String> header(ConsumerRecord<byte[], byte[]> r, String key) {
    Header h = r.headers().lastHeader(key);
    return h == null
        ? Optional.empty()
        : Optional.of(new String(h.value(), StandardCharsets.UTF_8));
  }

  private KafkaConsumer<byte[], byte[]> consumer() {
    Map<String, Object> props = new HashMap<>();
    props.put(ConsumerConfig.BOOTSTRAP_SERVERS_CONFIG, settings.bootstrapServers());
    props.put(ConsumerConfig.ENABLE_AUTO_COMMIT_CONFIG, false);
    props.put(ConsumerConfig.CLIENT_ID_CONFIG, "ledgerline-dead-letter-tool");
    return new KafkaConsumer<>(props, new ByteArrayDeserializer(), new ByteArrayDeserializer());
  }
}
