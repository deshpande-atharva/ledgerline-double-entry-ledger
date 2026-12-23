package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;

record CreateProcessorRequest(
    @Schema(description = "Code unique within the ledger", example = "SIM-A")
        @NotNull
        @Pattern(
            regexp = "[A-Z0-9][A-Z0-9_-]{0,31}",
            message = "must be 1 to 32 of A-Z, 0-9, _ or -")
        String code,
    @Schema(description = "Base URL of the processor's API", example = "http://localhost:18090")
        @NotNull
        @Size(min = 1, max = 2048)
        String baseUrl,
    @Schema(description = "Currency of the payments routed to this processor", example = "USD")
        @NotNull
        @Pattern(regexp = "[A-Z]{3}", message = "must be a three-letter ISO 4217 code")
        String currency,
    @Schema(description = "Routing order: lower values are tried first") @NotNull @Min(0)
        Integer priority,
    @NotNull Boolean enabled) {}
