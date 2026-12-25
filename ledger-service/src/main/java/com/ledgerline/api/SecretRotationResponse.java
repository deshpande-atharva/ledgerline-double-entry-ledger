package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.util.List;
import java.util.UUID;

@Schema(
    description =
        "A secret rotation. The new secret is returned only in the first response; the previous"
            + " secret keeps signing, alongside the new one, until its retiresAt.")
record SecretRotationResponse(
    UUID endpointId,
    UUID secretId,
    List<WebhookEndpointResponse.SecretView> secrets,
    @Schema(description = "New signing secret, present only in the first response", nullable = true)
        String secret) {}
