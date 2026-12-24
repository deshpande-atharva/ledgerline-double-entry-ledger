package com.ledgerline.consumer;

import com.ledgerline.outbox.EventSettings;
import java.util.HashMap;
import java.util.Map;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import org.apache.kafka.clients.admin.Admin;
import org.apache.kafka.clients.consumer.OffsetAndMetadata;
import org.apache.kafka.common.TopicPartition;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Transactional;

/** Progress of event consumers: inbox counts and committed Kafka offsets. */
@Component
public class ConsumerStatus {

  private final ConsumerRepository repository;
  private final EventSettings settings;

  ConsumerStatus(ConsumerRepository repository, EventSettings settings) {
    this.repository = repository;
    this.settings = settings;
  }

  /** Number of events in a consumer's inbox. */
  @Transactional(readOnly = true)
  public long consumedCount(String consumer) {
    return repository.consumedCount(consumer);
  }

  /** Number of events a consumer has parked until an earlier version arrives. */
  @Transactional(readOnly = true)
  public long parkedCount(String consumer) {
    return repository.parkedCount(consumer);
  }

  /** The committed offset of each partition of {@code topic} for a consumer group. */
  public Map<Integer, Long> committedOffsets(String groupId, String topic) {
    try (Admin admin = Admin.create(settings.adminProperties())) {
      Map<TopicPartition, OffsetAndMetadata> offsets =
          admin
              .listConsumerGroupOffsets(groupId)
              .partitionsToOffsetAndMetadata()
              .get(10, TimeUnit.SECONDS);
      Map<Integer, Long> result = new HashMap<>();
      offsets.forEach((tp, om) -> {
        if (tp.topic().equals(topic) && om != null) {
          result.put(tp.partition(), om.offset());
        }
      });
      return result;
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new IllegalStateException("interrupted while reading consumer offsets", e);
    } catch (ExecutionException | TimeoutException e) {
      throw new IllegalStateException("consumer offsets could not be read: " + e, e);
    }
  }
}
