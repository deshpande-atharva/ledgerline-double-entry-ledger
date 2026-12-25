package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.util.List;

record CreateWebhookEndpointRequest(
    @Schema(
            description =
                "https URL that receives the webhooks. Its host must resolve only to public"
                    + " addresses; this is checked now and again on every send.",
            example = "https://merchant.example/webhooks/ledgerline")
        @NotNull
        @Size(min = 10, max = 2048)
        String url,
    @Schema(
            description = "Public event types to receive",
            example = "[\"payment.captured\", \"refund.succeeded\"]")
        @NotNull
        @Size(min = 1, max = 16)
        List<@NotNull String> enabledEvents) {}
