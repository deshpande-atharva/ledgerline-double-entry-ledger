package com.ledgerline.consumer;

import static org.assertj.core.api.Assertions.assertThatCode;

import com.ledgerline.outbox.EventSettings;
import java.time.Duration;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.apache.kafka.common.serialization.ByteArraySerializer;
import org.junit.jupiter.api.Test;

class DeadLetterProducerSettingsTest {

  @Test
  void theDeadLetterProducerCanBeBuiltFromItsSettings() {
    EventSettings settings =
        new EventSettings(
            "localhost:1",
            "http://localhost:1",
            false,
            200,
            Duration.ofMillis(200),
            Duration.ofSeconds(2),
            Duration.ofSeconds(30),
            Duration.ofSeconds(30));
    assertThatCode(
            () -> {
              try (KafkaProducer<byte[], byte[]> producer =
                  new KafkaProducer<>(
                      ConsumerContainers.deadLetterProducerProperties(settings),
                      new ByteArraySerializer(),
                      new ByteArraySerializer())) {
                producer.close(Duration.ZERO);
              }
            })
        .doesNotThrowAnyException();
  }
}
