package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;

@Schema(
    description =
        "The new endpoint with its signing secret. The secret is returned only in the first"
            + " response; a replay of the request returns the endpoint without it.")
record CreatedWebhookEndpointResponse(
    @Schema(implementation = WebhookEndpointResponse.class) WebhookEndpointResponse endpoint,
    @Schema(
            description = "Signing secret (whsec_...), present only in the first response",
            nullable = true)
        String secret) {}
