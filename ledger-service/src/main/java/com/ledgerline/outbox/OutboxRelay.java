package com.ledgerline.outbox;

import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.Future;
import java.util.concurrent.ThreadLocalRandom;
import java.util.function.Supplier;
import org.apache.avro.specific.SpecificRecord;
import org.apache.kafka.clients.producer.Producer;
import org.apache.kafka.clients.producer.ProducerRecord;
import org.apache.kafka.clients.producer.RecordMetadata;
import org.apache.kafka.common.header.internals.RecordHeaders;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Publishes unpublished outbox rows to Kafka in insertion order, while it holds leadership.
 *
 * <p>Each batch is read with {@code published_at IS NULL}, never from a last published sequence
 * number: identity values are allocated at insert and can commit out of order, so a watermark would
 * skip rows that commit late. Records are sent in order with an idempotent producer; the rows are
 * marked published only after their acknowledgements, up to the first failure. After a failure the
 * producer is closed at once, so nothing behind the failed record is delivered ahead of it, and the
 * batch restarts from the oldest unpublished row after a backoff. A crash between an
 * acknowledgement and the mark publishes the row again: consumers deduplicate by event id.
 */
class OutboxRelay {

  static final String EVENT_ID_HEADER = "ledgerline-event-id";
  static final String EVENT_TYPE_HEADER = "ledgerline-event-type";
  static final String OUTBOX_SEQ_HEADER = "ledgerline-outbox-seq";

  private static final Logger log = LoggerFactory.getLogger(OutboxRelay.class);

  private final OutboxRepository outbox;
  private final RelayLeadership leadership;
  private final Supplier<Producer<String, Object>> producers;
  private final Runnable provisionTopics;
  private final EventSettings settings;
  private final MeterRegistry registry;
  private final Timer batchTimer;
  private volatile boolean leader;
  private volatile boolean running;
  private Producer<String, Object> producer;
  private Thread thread;
  private int failures;

  OutboxRelay(
      OutboxRepository outbox,
      RelayLeadership leadership,
      Supplier<Producer<String, Object>> producers,
      Runnable provisionTopics,
      EventSettings settings,
      MeterRegistry registry) {
    this.outbox = outbox;
    this.leadership = leadership;
    this.producers = producers;
    this.provisionTopics = provisionTopics;
    this.settings = settings;
    this.registry = registry;
    this.batchTimer =
        Timer.builder("ledger.outbox.relay.batch")
            .description("Time to publish one batch of outbox events")
            .register(registry);
    Gauge.builder("ledger.outbox.relay.leader", this, r -> r.leader ? 1 : 0)
        .description("1 while this instance's relay holds leadership")
        .register(registry);
  }

  synchronized void start() {
    if (running) {
      return;
    }
    running = true;
    thread = new Thread(this::loop, "outbox-relay");
    thread.setDaemon(true);
    thread.start();
  }

  synchronized void stop() {
    running = false;
    if (thread != null) {
      thread.interrupt();
      try {
        thread.join(Duration.ofSeconds(30));
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
      }
      thread = null;
    }
    closeProducer(Duration.ofSeconds(5));
    leadership.release();
    leader = false;
  }

  boolean isRunning() {
    return running;
  }

  boolean isLeader() {
    return leader;
  }

  private void loop() {
    while (running) {
      try {
        leader = leadership.holdOrAcquire();
        if (!leader) {
          closeProducer(Duration.ZERO);
          sleep(settings.relayPassivePoll());
          continue;
        }
        int published = batchTimer.recordCallable(this::publishBatch);
        failures = 0;
        if (published == 0) {
          sleep(settings.relayIdlePoll());
        }
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
        return;
      } catch (Exception e) {
        failures++;
        registry.counter("ledger.outbox.relay.errors", "type", category(e)).increment();
        log.warn(
            "Outbox relay batch failed ({} in a row): {} (root cause: {})",
            failures,
            e.toString(),
            rootCause(e).toString());
        closeProducer(Duration.ZERO);
        try {
          sleep(backoff());
        } catch (InterruptedException ie) {
          Thread.currentThread().interrupt();
          return;
        }
      }
    }
  }

  /**
   * Publishes one batch and returns how many rows it marked published.
   *
   * @throws PublishFailure if a record could not be published; earlier records are marked first
   */
  int publishBatch() {
    List<OutboxRepository.PendingEvent> batch = outbox.unpublished(settings.relayBatchSize());
    if (batch.isEmpty()) {
      return 0;
    }
    if (producer == null) {
      provisionTopics.run();
      producer = producers.get();
    }
    List<Future<RecordMetadata>> sent = new ArrayList<>(batch.size());
    RuntimeException sendFailure = null;
    for (OutboxRepository.PendingEvent event : batch) {
      try {
        sent.add(producer.send(record(event)));
      } catch (RuntimeException e) {
        sendFailure = e;
        break;
      }
    }
    if (!sent.isEmpty()) {
      producer.flush();
    }
    List<UUID> acknowledged = new ArrayList<>(sent.size());
    Exception failure = sendFailure;
    OutboxRepository.PendingEvent failed = sendFailure == null ? null : batch.get(sent.size());
    for (int i = 0; i < sent.size(); i++) {
      try {
        sent.get(i).get();
        acknowledged.add(batch.get(i).id());
      } catch (ExecutionException e) {
        failure = e.getCause() instanceof Exception cause ? cause : e;
        failed = batch.get(i);
        break;
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
        failure = e;
        failed = batch.get(i);
        break;
      }
    }
    int marked = markIfLeader(acknowledged);
    countPublished(batch, acknowledged.size());
    if (failure != null) {
      outbox.recordFailure(failed.id(), failure.toString());
      throw new PublishFailure(failed.id(), failure);
    }
    return marked;
  }

  private int markIfLeader(List<UUID> acknowledged) {
    if (acknowledged.isEmpty()) {
      return 0;
    }
    if (!leadership.holdOrAcquire()) {
      leader = false;
      log.warn(
          "Outbox relay lost leadership before marking {} published events; they will be"
              + " published again",
          acknowledged.size());
      return 0;
    }
    return outbox.markPublished(acknowledged);
  }

  private void countPublished(List<OutboxRepository.PendingEvent> batch, int count) {
    for (int i = 0; i < count; i++) {
      Counter.builder("ledger.outbox.relay.published")
          .description("Outbox events acknowledged by Kafka")
          .tag("topic", batch.get(i).topic())
          .register(registry)
          .increment();
    }
  }

  private static ProducerRecord<String, Object> record(OutboxRepository.PendingEvent event) {
    SpecificRecord value =
        AvroJson.decode(event.payloadJson(), EventTypes.byName(event.eventType()));
    RecordHeaders headers = new RecordHeaders();
    headers.add(EVENT_ID_HEADER, event.id().toString().getBytes(StandardCharsets.UTF_8));
    headers.add(EVENT_TYPE_HEADER, event.eventType().getBytes(StandardCharsets.UTF_8));
    headers.add(OUTBOX_SEQ_HEADER, Long.toString(event.seq()).getBytes(StandardCharsets.UTF_8));
    return new ProducerRecord<>(event.topic(), null, event.partitionKey(), value, headers);
  }

  private Duration backoff() {
    long base = Math.min(settings.relayMaxBackoff().toMillis(), 100L << Math.min(failures, 16));
    long jitter = ThreadLocalRandom.current().nextLong(base / 2 + 1);
    return Duration.ofMillis(base / 2 + jitter);
  }

  private void closeProducer(Duration timeout) {
    if (producer != null) {
      try {
        producer.close(timeout);
      } catch (RuntimeException e) {
        log.debug("Closing the relay producer failed", e);
      }
      producer = null;
    }
  }

  private static Throwable rootCause(Throwable e) {
    Throwable t = e;
    while (t.getCause() != null && t.getCause() != t) {
      t = t.getCause();
    }
    return t;
  }

  private static String category(Exception e) {
    Throwable t = e instanceof PublishFailure f ? f.getCause() : e;
    if (t instanceof org.apache.kafka.common.errors.SerializationException) {
      return "SERIALIZATION";
    }
    if (t instanceof org.apache.kafka.common.KafkaException) {
      return "BROKER";
    }
    if (t instanceof org.springframework.dao.DataAccessException) {
      return "DATABASE";
    }
    return "OTHER";
  }

  private static void sleep(Duration d) throws InterruptedException {
    Thread.sleep(d);
  }

  /** A record of the batch could not be published. */
  static final class PublishFailure extends RuntimeException {

    private static final long serialVersionUID = 1L;

    PublishFailure(UUID eventId, Throwable cause) {
      super("outbox event " + eventId + " was not published", cause);
    }
  }
}
