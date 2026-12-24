package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;

record CreateProcessorIntegrationRequest(
    @Schema(description = "Code unique across the system", example = "SIM-A")
        @NotNull
        @Pattern(
            regexp = "[A-Z0-9][A-Z0-9_-]{0,31}",
            message = "must be 1 to 32 of A-Z, 0-9, _ or -")
        String code,
    @Schema(description = "Base URL of the processor's API", example = "http://localhost:18090")
        @NotNull
        @Size(min = 1, max = 2048)
        String baseUrl,
    @Schema(
            description =
                "Name of the configuration key under ledgerline.payments.callbacks.secrets that"
                    + " holds the callback signing secret; defaults to the code. Never the secret"
                    + " itself.",
            example = "SIM-A")
        @Pattern(
            regexp = "[A-Za-z0-9][A-Za-z0-9_.-]{0,63}",
            message = "must be 1 to 64 of letters, digits, _, . or -")
        String callbackSecretRef,
    @NotNull Boolean enabled) {}
