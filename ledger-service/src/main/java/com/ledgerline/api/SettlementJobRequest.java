package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import java.time.LocalDate;
import java.util.UUID;

record SettlementJobRequest(
    @Schema(description = "Processor integration code", example = "SIM-A") @NotNull
        String integration,
    @NotNull UUID ledgerId,
    @Schema(example = "USD")
        @NotNull
        @Pattern(regexp = "[A-Z]{3}", message = "must be a three-letter ISO 4217 code")
        String currency,
    @Schema(description = "Settlement date of the batch", example = "2026-12-28") @NotNull
        LocalDate settlementDate) {}
