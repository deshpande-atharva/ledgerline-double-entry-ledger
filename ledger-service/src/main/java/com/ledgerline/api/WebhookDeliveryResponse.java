package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.List;
import java.util.UUID;

record WebhookDeliveryResponse(
    UUID id,
    UUID endpointId,
    @Schema(description = "Public event id; receivers deduplicate by it") UUID eventId,
    String eventType,
    @Schema(allowableValues = {"PENDING", "DELIVERING", "SUCCEEDED", "FAILED", "CANCELED"})
        String status,
    @Schema(description = "Attempts made in total") int attemptCount,
    @Schema(description = "Attempts since creation or the last manual redelivery")
        int cycleAttempts,
    @Schema(description = "Most attempts the current cycle may make") int maxAttempts,
    int redeliveries,
    Instant nextAttemptAt,
    Instant leaseUntil,
    Integer lastHttpStatus,
    String lastErrorClass,
    Instant createdAt,
    Instant completedAt,
    @Schema(description = "The exact body sent on every attempt") String payload,
    @Schema(description = "Attempts, oldest first; present only on the single-delivery view")
        List<AttemptView> attempts) {

  record AttemptView(
      int attemptNo,
      Instant startedAt,
      Instant finishedAt,
      Integer httpStatus,
      Integer latencyMs,
      String errorClass,
      @Schema(description = "Up to the first 256 bytes of the response body")
          String responseExcerpt,
      @Schema(description = "Ids of the secrets the request was signed with")
          List<UUID> signedWith) {}
}
