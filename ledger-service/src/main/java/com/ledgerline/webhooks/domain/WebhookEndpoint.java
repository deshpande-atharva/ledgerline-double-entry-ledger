package com.ledgerline.webhooks.domain;

import java.time.Instant;
import java.util.List;
import java.util.Optional;
import java.util.UUID;

/** A merchant URL that receives signed webhooks for the event types it subscribes to. */
public record WebhookEndpoint(
    UUID id,
    UUID ledgerId,
    UUID merchantId,
    String url,
    List<WebhookEventType> enabledEvents,
    EndpointStatus status,
    Optional<DisabledReason> disabledReason,
    UUID createdBy,
    UUID updatedBy,
    Instant createdAt,
    Instant updatedAt) {

  public WebhookEndpoint {
    enabledEvents = List.copyOf(enabledEvents);
  }

  public boolean subscribedTo(WebhookEventType type) {
    return status == EndpointStatus.ENABLED && enabledEvents.contains(type);
  }
}
