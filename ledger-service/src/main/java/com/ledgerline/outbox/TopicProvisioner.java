package com.ledgerline.outbox;

import java.util.ArrayList;
import java.util.List;
import java.util.Set;
import java.util.concurrent.ExecutionException;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import org.apache.kafka.clients.admin.Admin;
import org.apache.kafka.clients.admin.NewTopic;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Component;

/**
 * Creates the event topics and their dead-letter topics if they do not exist. Records are keyed by
 * aggregate id, so the partition count bounds consumer parallelism; changing it later moves keys
 * between partitions and loses per-aggregate order across the change.
 */
@Component
public class TopicProvisioner {

  private final EventSettings settings;
  private final int partitions;
  private final short replicationFactor;
  private volatile boolean provisioned;

  TopicProvisioner(
      EventSettings settings,
      @Value("${ledgerline.events.topics.partitions:3}") int partitions,
      @Value("${ledgerline.events.topics.replication-factor:1}") short replicationFactor) {
    this.settings = settings;
    this.partitions = partitions;
    this.replicationFactor = replicationFactor;
  }

  public int partitions() {
    return partitions;
  }

  /**
   * Creates the missing topics.
   *
   * @throws IllegalStateException if the broker could not be reached or refused
   */
  public void ensureTopics() {
    if (provisioned) {
      return;
    }
    try (Admin admin = Admin.create(settings.adminProperties())) {
      Set<String> existing = admin.listTopics().names().get(15, TimeUnit.SECONDS);
      List<NewTopic> missing = new ArrayList<>();
      for (String topic : EventTopics.ALL) {
        for (String name : List.of(topic, EventTopics.deadLetter(topic))) {
          if (!existing.contains(name)) {
            missing.add(new NewTopic(name, partitions, replicationFactor));
          }
        }
      }
      if (!missing.isEmpty()) {
        try {
          admin.createTopics(missing).all().get(15, TimeUnit.SECONDS);
        } catch (ExecutionException e) {
          if (!(e.getCause() instanceof org.apache.kafka.common.errors.TopicExistsException)) {
            throw e;
          }
        }
      }
      provisioned = true;
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new IllegalStateException("interrupted while creating event topics", e);
    } catch (ExecutionException | TimeoutException e) {
      throw new IllegalStateException("event topics could not be created: " + e, e);
    }
  }
}
