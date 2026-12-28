package com.ledgerline.chaos.oracle;

import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Properties;
import java.util.Set;
import org.apache.kafka.clients.admin.Admin;
import org.apache.kafka.clients.admin.AdminClientConfig;
import org.apache.kafka.clients.consumer.ConsumerConfig;
import org.apache.kafka.clients.consumer.ConsumerRecord;
import org.apache.kafka.clients.consumer.KafkaConsumer;
import org.apache.kafka.common.TopicPartition;
import org.apache.kafka.common.header.Header;
import org.apache.kafka.common.serialization.ByteArrayDeserializer;

/** Reads every Ledgerline topic from the beginning and collects the event ids it carries. */
public final class KafkaEvents {

  /** Event ids with how often each was published, and the number of dead-lettered records. */
  public record Contents(Map<String, Integer> eventIds, long deadLettered) {}

  private KafkaEvents() {}

  public static Contents read(String bootstrap) throws Exception {
    Map<String, Integer> ids = new HashMap<>();
    long dlt = 0;
    Properties props = new Properties();
    props.put(AdminClientConfig.BOOTSTRAP_SERVERS_CONFIG, bootstrap);
    try (Admin admin = Admin.create(props)) {
      Set<String> topics = admin.listTopics().names().get();
      props.put(
          ConsumerConfig.KEY_DESERIALIZER_CLASS_CONFIG, ByteArrayDeserializer.class.getName());
      props.put(
          ConsumerConfig.VALUE_DESERIALIZER_CLASS_CONFIG, ByteArrayDeserializer.class.getName());
      props.put(ConsumerConfig.ENABLE_AUTO_COMMIT_CONFIG, "false");
      props.put(ConsumerConfig.ISOLATION_LEVEL_CONFIG, "read_committed");
      try (KafkaConsumer<byte[], byte[]> consumer = new KafkaConsumer<>(props)) {
        List<TopicPartition> partitions = new ArrayList<>();
        for (String topic : topics) {
          if (topic.startsWith("ledgerline.")) {
            consumer
                .partitionsFor(topic)
                .forEach(p -> partitions.add(new TopicPartition(p.topic(), p.partition())));
          }
        }
        consumer.assign(partitions);
        consumer.seekToBeginning(partitions);
        Map<TopicPartition, Long> end = consumer.endOffsets(partitions);
        Instant deadline = Instant.now().plus(Duration.ofMinutes(3));
        while (Instant.now().isBefore(deadline)
            && partitions.stream().anyMatch(p -> consumer.position(p) < end.get(p))) {
          for (ConsumerRecord<byte[], byte[]> r : consumer.poll(Duration.ofSeconds(1))) {
            if (r.topic().endsWith(".dlt")) {
              dlt++;
              continue;
            }
            Header h = r.headers().lastHeader("ledgerline-event-id");
            if (h != null) {
              ids.merge(new String(h.value(), StandardCharsets.UTF_8), 1, Integer::sum);
            }
          }
        }
      }
    }
    return new Contents(ids, dlt);
  }
}
