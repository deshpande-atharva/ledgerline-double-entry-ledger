package com.ledgerline.webhooks.domain;

import java.time.Instant;
import java.util.Optional;
import java.util.UUID;

/** One webhook to one endpoint for one public event, with the exact body sent on every attempt. */
public record WebhookDelivery(
    UUID id,
    UUID endpointId,
    UUID eventId,
    WebhookEventType eventType,
    String payload,
    DeliveryStatus status,
    int attemptCount,
    int cycleAttempts,
    int redeliveries,
    int maxAttempts,
    Optional<Instant> nextAttemptAt,
    Optional<UUID> leaseId,
    Optional<Instant> leaseUntil,
    Optional<Integer> lastHttpStatus,
    Optional<String> lastErrorClass,
    Instant createdAt,
    Optional<Instant> completedAt) {}
