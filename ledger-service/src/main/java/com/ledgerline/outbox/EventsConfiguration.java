package com.ledgerline.outbox;

import io.confluent.kafka.schemaregistry.client.SchemaRegistryClientConfig;
import io.confluent.kafka.serializers.AbstractKafkaSchemaSerDeConfig;
import io.confluent.kafka.serializers.KafkaAvroSerializer;
import io.confluent.kafka.serializers.subject.RecordNameStrategy;
import java.time.Duration;
import java.util.HashMap;
import java.util.Map;
import org.apache.kafka.clients.producer.ProducerConfig;
import org.apache.kafka.common.serialization.StringSerializer;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

@Configuration(proxyBeanMethods = false)
class EventsConfiguration {

  @Bean
  EventSettings eventSettings(
      @Value("${ledgerline.events.bootstrap-servers}") String bootstrapServers,
      @Value("${ledgerline.events.schema-registry-url}") String schemaRegistryUrl,
      @Value("${ledgerline.events.auto-register-schemas:false}") boolean autoRegister,
      @Value("${ledgerline.events.relay.batch-size:200}") int batchSize,
      @Value("${ledgerline.events.relay.idle-poll:200ms}") Duration idlePoll,
      @Value("${ledgerline.events.relay.passive-poll:2s}") Duration passivePoll,
      @Value("${ledgerline.events.relay.max-backoff:30s}") Duration maxBackoff,
      @Value("${ledgerline.events.relay.delivery-timeout:30s}") Duration deliveryTimeout) {
    return new EventSettings(
        bootstrapServers,
        schemaRegistryUrl,
        autoRegister,
        batchSize,
        idlePoll,
        passivePoll,
        maxBackoff,
        deliveryTimeout);
  }

  /**
   * Producer settings of the relay. Idempotence with acks=all and at most five requests in flight
   * keeps each partition's records in send order across retries, without duplicates from the
   * producer's own retries.
   */
  private static final int LINGER_MS = 5;

  static Map<String, Object> producerProperties(EventSettings settings) {
    Map<String, Object> p = new HashMap<>();
    p.put(ProducerConfig.BOOTSTRAP_SERVERS_CONFIG, settings.bootstrapServers());
    p.put(ProducerConfig.CLIENT_ID_CONFIG, "ledgerline-outbox-relay");
    p.put(ProducerConfig.ENABLE_IDEMPOTENCE_CONFIG, true);
    p.put(ProducerConfig.ACKS_CONFIG, "all");
    p.put(ProducerConfig.MAX_IN_FLIGHT_REQUESTS_PER_CONNECTION, 5);
    p.put(ProducerConfig.RETRIES_CONFIG, Integer.MAX_VALUE);
    long delivery = settings.deliveryTimeout().toMillis();
    p.put(ProducerConfig.DELIVERY_TIMEOUT_MS_CONFIG, (int) delivery);
    p.put(ProducerConfig.REQUEST_TIMEOUT_MS_CONFIG, (int) Math.min(delivery - LINGER_MS, 10_000));
    p.put(ProducerConfig.LINGER_MS_CONFIG, LINGER_MS);
    p.put(ProducerConfig.MAX_BLOCK_MS_CONFIG, (int) Math.min(delivery, 10_000));
    p.put(ProducerConfig.KEY_SERIALIZER_CLASS_CONFIG, StringSerializer.class);
    p.put(ProducerConfig.VALUE_SERIALIZER_CLASS_CONFIG, KafkaAvroSerializer.class);
    p.put(AbstractKafkaSchemaSerDeConfig.SCHEMA_REGISTRY_URL_CONFIG, settings.schemaRegistryUrl());
    p.put(AbstractKafkaSchemaSerDeConfig.AUTO_REGISTER_SCHEMAS, settings.autoRegisterSchemas());
    p.put(AbstractKafkaSchemaSerDeConfig.VALUE_SUBJECT_NAME_STRATEGY, RecordNameStrategy.class);
    p.put(SchemaRegistryClientConfig.HTTP_CONNECT_TIMEOUT_MS, 10_000);
    p.put(SchemaRegistryClientConfig.HTTP_READ_TIMEOUT_MS, 10_000);
    return p;
  }
}
