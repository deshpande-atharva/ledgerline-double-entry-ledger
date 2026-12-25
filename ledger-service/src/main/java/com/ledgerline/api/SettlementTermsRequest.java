package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;

record SettlementTermsRequest(
    @Schema(description = "Code of the business calendar", example = "US-ACH") @NotNull
        String calendar,
    @Schema(description = "Local cutoff time in the calendar's zone, HH:mm", example = "17:00")
        @NotNull
        @Pattern(regexp = "([01][0-9]|2[0-3]):[0-5][0-9]", message = "must be HH:mm")
        String cutoffLocalTime,
    @Schema(description = "Business days from trade day to settlement day", example = "1")
        @NotNull
        @Min(0)
        @Max(30)
        Integer settlementLagBusinessDays) {}
