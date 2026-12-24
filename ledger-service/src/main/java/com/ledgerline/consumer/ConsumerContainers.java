package com.ledgerline.consumer;

import com.ledgerline.outbox.EventSettings;
import com.ledgerline.outbox.EventTopics;
import io.micrometer.core.instrument.MeterRegistry;
import java.time.Duration;
import java.util.Collection;
import java.util.HashMap;
import java.util.Map;
import org.apache.avro.specific.SpecificRecord;
import org.apache.kafka.clients.consumer.ConsumerConfig;
import org.apache.kafka.clients.producer.ProducerConfig;
import org.apache.kafka.common.TopicPartition;
import org.apache.kafka.common.serialization.ByteArrayDeserializer;
import org.apache.kafka.common.serialization.ByteArraySerializer;
import org.springframework.beans.factory.DisposableBean;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.kafka.core.DefaultKafkaConsumerFactory;
import org.springframework.kafka.core.DefaultKafkaProducerFactory;
import org.springframework.kafka.core.KafkaTemplate;
import org.springframework.kafka.core.MicrometerConsumerListener;
import org.springframework.kafka.listener.AcknowledgingMessageListener;
import org.springframework.kafka.listener.ConcurrentMessageListenerContainer;
import org.springframework.kafka.listener.ConsumerRecordRecoverer;
import org.springframework.kafka.listener.ContainerProperties;
import org.springframework.kafka.listener.DeadLetterPublishingRecoverer;
import org.springframework.kafka.listener.DefaultErrorHandler;
import org.springframework.kafka.support.ExponentialBackOffWithMaxRetries;
import org.springframework.stereotype.Component;

/**
 * Builds listener containers for event consumers. A container acknowledges a record only after the
 * consumer's database transaction committed. A record that fails is retried with bounded
 * exponential backoff and then published, with its original key, value and headers plus the
 * failure, to the topic's dead-letter topic; a record that cannot be read as an event goes there at
 * once. The offset of a dead-lettered record is then committed.
 */
@Component
public class ConsumerContainers implements DisposableBean {

  private final EventSettings settings;
  private final IdempotentConsumer consumer;
  private final EventDeserializer deserializer;
  private final MeterRegistry registry;
  private final DefaultKafkaProducerFactory<byte[], byte[]> deadLetterProducers;
  private final KafkaTemplate<byte[], byte[]> deadLetters;
  private final int retries;
  private final Duration initialBackoff;
  private final Duration maxBackoff;

  ConsumerContainers(
      EventSettings settings,
      IdempotentConsumer consumer,
      EventDeserializer deserializer,
      MeterRegistry registry,
      @Value("${ledgerline.events.consumers.retries:4}") int retries,
      @Value("${ledgerline.events.consumers.initial-backoff:200ms}") Duration initialBackoff,
      @Value("${ledgerline.events.consumers.max-backoff:5s}") Duration maxBackoff) {
    this.settings = settings;
    this.consumer = consumer;
    this.deserializer = deserializer;
    this.registry = registry;
    this.retries = retries;
    this.initialBackoff = initialBackoff;
    this.maxBackoff = maxBackoff;
    this.deadLetterProducers =
        new DefaultKafkaProducerFactory<>(
            deadLetterProducerProperties(settings),
            new ByteArraySerializer(),
            new ByteArraySerializer());
    this.deadLetters = new KafkaTemplate<>(deadLetterProducers);
  }

  /**
   * Producer settings of dead-letter publication. The delivery timeout must cover the linger time
   * plus the request timeout, or the producer cannot be built.
   */
  static Map<String, Object> deadLetterProducerProperties(EventSettings settings) {
    Map<String, Object> producer = new HashMap<>();
    producer.put(ProducerConfig.BOOTSTRAP_SERVERS_CONFIG, settings.bootstrapServers());
    producer.put(ProducerConfig.CLIENT_ID_CONFIG, "ledgerline-dead-letters");
    producer.put(ProducerConfig.ENABLE_IDEMPOTENCE_CONFIG, true);
    producer.put(ProducerConfig.ACKS_CONFIG, "all");
    producer.put(ProducerConfig.MAX_BLOCK_MS_CONFIG, 10_000);
    producer.put(ProducerConfig.DELIVERY_TIMEOUT_MS_CONFIG, 30_000);
    producer.put(ProducerConfig.REQUEST_TIMEOUT_MS_CONFIG, 10_000);
    producer.put(ProducerConfig.LINGER_MS_CONFIG, 5);
    return producer;
  }

  public ConcurrentMessageListenerContainer<byte[], byte[]> create(
      EventHandler handler, String groupId, Collection<String> topics, int concurrency) {
    Map<String, Object> props = new HashMap<>();
    props.put(ConsumerConfig.BOOTSTRAP_SERVERS_CONFIG, settings.bootstrapServers());
    props.put(ConsumerConfig.GROUP_ID_CONFIG, groupId);
    props.put(ConsumerConfig.ENABLE_AUTO_COMMIT_CONFIG, false);
    props.put(ConsumerConfig.AUTO_OFFSET_RESET_CONFIG, "earliest");
    props.put(ConsumerConfig.MAX_POLL_RECORDS_CONFIG, 100);
    DefaultKafkaConsumerFactory<byte[], byte[]> factory =
        new DefaultKafkaConsumerFactory<>(
            props, new ByteArrayDeserializer(), new ByteArrayDeserializer());
    factory.addListener(new MicrometerConsumerListener<>(registry));

    ContainerProperties properties = new ContainerProperties(topics.toArray(String[]::new));
    properties.setGroupId(groupId);
    properties.setClientId(groupId);
    properties.setAckMode(ContainerProperties.AckMode.MANUAL_IMMEDIATE);
    properties.setMessageListener(
        (AcknowledgingMessageListener<byte[], byte[]>)
            (record, ack) -> {
              SpecificRecord event = deserializer.read(record.topic(), record.value());
              consumer.consume(
                  handler,
                  new IncomingEvent(
                      record.topic(), record.partition(), record.offset(), record.value(), event));
              ack.acknowledge();
            });

    ConcurrentMessageListenerContainer<byte[], byte[]> container =
        new ConcurrentMessageListenerContainer<>(factory, properties);
    container.setConcurrency(concurrency);
    container.setCommonErrorHandler(errorHandler(handler));
    container.setBeanName(groupId);
    return container;
  }

  private DefaultErrorHandler errorHandler(EventHandler handler) {
    DeadLetterPublishingRecoverer publisher =
        new DeadLetterPublishingRecoverer(
            deadLetters,
            (record, e) -> new TopicPartition(EventTopics.deadLetter(record.topic()), -1));
    publisher.setFailIfSendResultIsError(true);
    ConsumerRecordRecoverer recoverer =
        (record, e) -> {
          publisher.accept(record, e);
          registry
              .counter(
                  "ledger.consumer.dead.letters",
                  "topic",
                  record.topic(),
                  "consumer",
                  handler.consumerName().replaceAll("-v[0-9]+$", ""))
              .increment();
        };
    ExponentialBackOffWithMaxRetries backOff = new ExponentialBackOffWithMaxRetries(retries);
    backOff.setInitialInterval(initialBackoff.toMillis());
    backOff.setMultiplier(2.0);
    backOff.setMaxInterval(maxBackoff.toMillis());
    DefaultErrorHandler errorHandler = new DefaultErrorHandler(recoverer, backOff);
    errorHandler.addNotRetryableExceptions(PoisonEventException.class);
    errorHandler.setAckAfterHandle(true);
    errorHandler.setCommitRecovered(true);
    return errorHandler;
  }

  KafkaTemplate<byte[], byte[]> deadLetterTemplate() {
    return deadLetters;
  }

  @Override
  public void destroy() {
    deadLetterProducers.destroy();
  }
}
