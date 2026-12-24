package com.ledgerline.outbox;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatCode;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.time.Duration;
import java.util.Map;
import org.apache.kafka.clients.admin.Admin;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.apache.kafka.clients.producer.ProducerConfig;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;

class RelayProducerSettingsTest {

  @ParameterizedTest
  @ValueSource(longs = {1_000, 8_000, 10_004, 10_005, 30_000, 120_000})
  void theRelayProducerCanBeBuiltForEveryAllowedDeliveryTimeout(long deliveryMillis) {
    Map<String, Object> properties =
        EventsConfiguration.producerProperties(settings(Duration.ofMillis(deliveryMillis)));
    assertThat(properties)
        .containsEntry(ProducerConfig.ENABLE_IDEMPOTENCE_CONFIG, true)
        .containsEntry(ProducerConfig.ACKS_CONFIG, "all")
        .containsEntry(ProducerConfig.MAX_IN_FLIGHT_REQUESTS_PER_CONNECTION, 5);
    assertThatCode(
            () -> {
              try (KafkaProducer<String, Object> producer = new KafkaProducer<>(properties)) {
                producer.close(Duration.ZERO);
              }
            })
        .doesNotThrowAnyException();
  }

  @Test
  void theAdminClientCanBeBuiltFromTheSettings() {
    assertThatCode(
            () -> {
              try (Admin admin = Admin.create(settings(Duration.ofSeconds(30)).adminProperties())) {
                admin.close(Duration.ZERO);
              }
            })
        .doesNotThrowAnyException();
  }

  @Test
  void aDeliveryTimeoutBelowOneSecondIsRejected() {
    assertThatThrownBy(() -> settings(Duration.ofMillis(999)))
        .isInstanceOf(IllegalArgumentException.class);
  }

  private static EventSettings settings(Duration delivery) {
    return new EventSettings(
        "localhost:1",
        "http://localhost:1",
        false,
        200,
        Duration.ofMillis(200),
        Duration.ofSeconds(2),
        Duration.ofSeconds(30),
        delivery);
  }
}
