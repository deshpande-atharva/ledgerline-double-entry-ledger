package com.ledgerline.outbox;

import java.time.Duration;
import java.util.Map;
import java.util.Objects;
import org.apache.kafka.clients.admin.AdminClientConfig;

/**
 * Connection and timing settings of event publication.
 *
 * @param bootstrapServers Kafka bootstrap servers
 * @param schemaRegistryUrl Schema Registry base URL
 * @param autoRegisterSchemas whether the producer may register schemas; off in production, where
 *     schemas are registered and checked for compatibility before deployment
 * @param relayBatchSize most outbox rows published per batch
 * @param relayIdlePoll wait after a batch that found nothing to publish
 * @param relayPassivePoll how often a passive relay tries to become the leader
 * @param relayMaxBackoff upper bound of the wait after a failed batch
 * @param deliveryTimeout bound on one send, including the producer's retries
 */
public record EventSettings(
    String bootstrapServers,
    String schemaRegistryUrl,
    boolean autoRegisterSchemas,
    int relayBatchSize,
    Duration relayIdlePoll,
    Duration relayPassivePoll,
    Duration relayMaxBackoff,
    Duration deliveryTimeout) {

  public EventSettings {
    Objects.requireNonNull(bootstrapServers, "bootstrapServers");
    Objects.requireNonNull(schemaRegistryUrl, "schemaRegistryUrl");
    if (relayBatchSize < 1 || relayBatchSize > 10_000) {
      throw new IllegalArgumentException("relay batch size must be between 1 and 10000");
    }
    Objects.requireNonNull(deliveryTimeout, "deliveryTimeout");
    if (deliveryTimeout.toMillis() < 1_000) {
      throw new IllegalArgumentException("delivery timeout must be at least one second");
    }
  }

  /**
   * Settings of an admin client for this broker. The default API timeout must not be below the
   * request timeout, or the client cannot be built.
   */
  public Map<String, Object> adminProperties() {
    return Map.of(
        AdminClientConfig.BOOTSTRAP_SERVERS_CONFIG,
        bootstrapServers,
        AdminClientConfig.REQUEST_TIMEOUT_MS_CONFIG,
        10_000,
        AdminClientConfig.DEFAULT_API_TIMEOUT_MS_CONFIG,
        10_000);
  }
}
