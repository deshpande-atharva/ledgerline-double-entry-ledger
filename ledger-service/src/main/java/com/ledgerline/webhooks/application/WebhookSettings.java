package com.ledgerline.webhooks.application;

import com.ledgerline.webhooks.domain.RetrySchedule;
import java.time.Duration;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.Set;
import java.util.stream.Collectors;
import org.springframework.boot.context.properties.ConfigurationProperties;
import org.springframework.boot.context.properties.bind.DefaultValue;

/**
 * Configuration of merchant webhooks.
 *
 * @param encryptionKeys AES-256 keys that encrypt signing secrets, by key id, base64 encoded; set
 *     from the environment, never committed
 * @param activeKeyId the key that encrypts new secrets; older keys only decrypt
 * @param httpAllowlist hosts that may receive plain http and are exempt from address checks; empty
 *     except in local and test configurations
 * @param retryDelays waits after the first, second, ... failed attempt of a delivery
 * @param retryJitter relative random spread of each wait
 * @param lease how long a claimed delivery belongs to its worker; longer than the request timeout
 * @param connectTimeout TCP and TLS connect timeout of one attempt
 * @param requestTimeout total time of one attempt, from connecting to reading the response excerpt
 * @param autoDisableAfter consecutive failed deliveries that disable an endpoint
 * @param autoDisablePeriod how long an endpoint must have had no successful delivery to be disabled
 * @param rotationOverlap how long a replaced secret keeps signing after a rotation
 * @param idempotencyLockTimeout bound on waiting for an idempotency key held by another request
 * @param dispatcher the delivery workers
 */
@ConfigurationProperties("ledgerline.webhooks")
public record WebhookSettings(
    @DefaultValue Map<String, String> encryptionKeys,
    String activeKeyId,
    @DefaultValue List<String> httpAllowlist,
    @DefaultValue({"1m", "5m", "30m", "2h", "6h", "12h", "24h", "24h"}) List<Duration> retryDelays,
    @DefaultValue("0.2") double retryJitter,
    @DefaultValue("60s") Duration lease,
    @DefaultValue("10s") Duration connectTimeout,
    @DefaultValue("10s") Duration requestTimeout,
    @DefaultValue("5") int autoDisableAfter,
    @DefaultValue("72h") Duration autoDisablePeriod,
    @DefaultValue("24h") Duration rotationOverlap,
    @DefaultValue("5s") Duration idempotencyLockTimeout,
    @DefaultValue Dispatcher dispatcher) {

  /**
   * The delivery workers.
   *
   * @param enabled whether this instance dispatches deliveries
   * @param threads concurrent workers, each claiming its own batches
   * @param batchSize deliveries claimed per batch
   * @param pollInterval wait after a worker found nothing due
   * @param maintenanceInterval how often secrets are retired, abandoned deliveries canceled and the
   *     backlog gauges refreshed
   */
  public record Dispatcher(
      @DefaultValue("true") boolean enabled,
      @DefaultValue("2") int threads,
      @DefaultValue("20") int batchSize,
      @DefaultValue("1s") Duration pollInterval,
      @DefaultValue("30s") Duration maintenanceInterval) {}

  public WebhookSettings {
    encryptionKeys = Map.copyOf(encryptionKeys);
    httpAllowlist = List.copyOf(httpAllowlist);
    retryDelays = List.copyOf(retryDelays);
    if (lease.compareTo(requestTimeout.plus(connectTimeout)) <= 0) {
      throw new IllegalArgumentException(
          "ledgerline.webhooks.lease must exceed the connect and request timeouts together");
    }
    if (autoDisableAfter < 1) {
      throw new IllegalArgumentException("ledgerline.webhooks.auto-disable-after must be positive");
    }
    if (dispatcher.threads() < 1 || dispatcher.batchSize() < 1) {
      throw new IllegalArgumentException(
          "webhook dispatcher threads and batch size must be positive");
    }
  }

  public RetrySchedule retrySchedule() {
    return new RetrySchedule(retryDelays, retryJitter);
  }

  public Set<String> allowlistedHosts() {
    return httpAllowlist.stream()
        .map(h -> h.toLowerCase(Locale.ROOT))
        .collect(Collectors.toUnmodifiableSet());
  }

  public Optional<String> activeKey() {
    return Optional.ofNullable(activeKeyId).filter(id -> !id.isBlank());
  }
}
