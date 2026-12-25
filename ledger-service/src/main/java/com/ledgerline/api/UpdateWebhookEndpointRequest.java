package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;
import java.util.List;

record UpdateWebhookEndpointRequest(
    @Schema(description = "New URL, checked like a new registration") @Size(min = 10, max = 2048)
        String url,
    @Schema(description = "New list of public event types") @Size(min = 1, max = 16)
        List<String> enabledEvents,
    @Schema(
            description =
                "ENABLED or DISABLED. Disabling cancels the endpoint's pending deliveries;"
                    + " enabling again does not restore them.")
        @Pattern(regexp = "ENABLED|DISABLED", message = "must be ENABLED or DISABLED")
        String status) {}
