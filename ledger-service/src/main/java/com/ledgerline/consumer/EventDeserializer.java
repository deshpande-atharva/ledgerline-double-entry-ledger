package com.ledgerline.consumer;

import com.ledgerline.outbox.EventSettings;
import io.confluent.kafka.schemaregistry.client.SchemaRegistryClientConfig;
import io.confluent.kafka.serializers.AbstractKafkaSchemaSerDeConfig;
import io.confluent.kafka.serializers.KafkaAvroDeserializer;
import io.confluent.kafka.serializers.KafkaAvroDeserializerConfig;
import java.util.Map;
import org.apache.avro.specific.SpecificRecord;
import org.springframework.stereotype.Component;

/**
 * Reads event bytes with the schema they were written with, resolved against the generated class of
 * this build, so a consumer reads events written by newer compatible schemas.
 */
@Component
public class EventDeserializer {

  private final KafkaAvroDeserializer deserializer = new KafkaAvroDeserializer();

  EventDeserializer(EventSettings settings) {
    deserializer.configure(
        Map.of(
            AbstractKafkaSchemaSerDeConfig.SCHEMA_REGISTRY_URL_CONFIG,
            settings.schemaRegistryUrl(),
            KafkaAvroDeserializerConfig.SPECIFIC_AVRO_READER_CONFIG,
            true,
            SchemaRegistryClientConfig.HTTP_CONNECT_TIMEOUT_MS,
            10_000,
            SchemaRegistryClientConfig.HTTP_READ_TIMEOUT_MS,
            10_000),
        false);
  }

  /**
   * Deserializes one record value.
   *
   * @throws PoisonEventException if the bytes are not an event this consumer can read
   */
  public SpecificRecord read(String topic, byte[] payload) {
    if (payload == null) {
      throw new PoisonEventException("record on " + topic + " has no value", null);
    }
    Object value;
    try {
      value = deserializer.deserialize(topic, payload);
    } catch (org.apache.kafka.common.errors.SerializationException e) {
      if (isRegistryUnavailable(e)) {
        throw e;
      }
      throw new PoisonEventException("record on " + topic + " is not a readable event", e);
    }
    if (!(value instanceof SpecificRecord record)
        || record.getSchema().getField("envelope") == null) {
      throw new PoisonEventException("record on " + topic + " is not a Ledgerline event", null);
    }
    return record;
  }

  private static boolean isRegistryUnavailable(Throwable e) {
    for (Throwable t = e; t != null; t = t.getCause()) {
      if (t instanceof java.io.IOException) {
        return true;
      }
    }
    return false;
  }
}
