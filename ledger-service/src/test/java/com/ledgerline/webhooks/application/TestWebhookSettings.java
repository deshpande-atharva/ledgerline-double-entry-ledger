package com.ledgerline.webhooks.application;

import java.time.Duration;
import java.util.List;
import java.util.Map;

/** Settings for unit tests of the webhook module. */
public final class TestWebhookSettings {

  private TestWebhookSettings() {}

  public static WebhookSettings with(Map<String, String> keys, String activeKeyId) {
    return with(keys, activeKeyId, List.of("localhost", "127.0.0.1"), Duration.ofSeconds(2));
  }

  public static WebhookSettings with(
      Map<String, String> keys, String activeKeyId, List<String> allowlist, Duration timeout) {
    return new WebhookSettings(
        keys,
        activeKeyId,
        allowlist,
        List.of(Duration.ofMillis(10), Duration.ofMillis(20)),
        0.2,
        timeout.multipliedBy(3),
        timeout,
        timeout,
        5,
        Duration.ofHours(72),
        Duration.ofHours(24),
        Duration.ofSeconds(5),
        new WebhookSettings.Dispatcher(
            false, 1, 10, Duration.ofMillis(100), Duration.ofSeconds(1)));
  }
}
