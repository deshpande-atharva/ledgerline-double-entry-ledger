package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.List;
import java.util.UUID;

record WebhookEndpointResponse(
    UUID id,
    UUID merchantId,
    UUID ledgerId,
    String url,
    List<String> enabledEvents,
    @Schema(allowableValues = {"ENABLED", "DISABLED"}) String status,
    @Schema(
            description = "Why the endpoint is disabled",
            allowableValues = {"MANUAL", "GONE", "FAILING"})
        String disabledReason,
    @Schema(description = "Signing secrets as metadata; secret values are never returned here")
        List<SecretView> secrets,
    Instant createdAt,
    Instant updatedAt) {

  record SecretView(
      UUID id,
      @Schema(allowableValues = {"ACTIVE", "RETIRING", "RETIRED"}) String status,
      Instant retiresAt,
      Instant createdAt) {}
}
