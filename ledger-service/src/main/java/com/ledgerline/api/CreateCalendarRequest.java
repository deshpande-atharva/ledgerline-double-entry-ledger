package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;

record CreateCalendarRequest(
    @Schema(description = "Code unique across the system", example = "US-ACH")
        @NotNull
        @Pattern(
            regexp = "[A-Z0-9][A-Z0-9_-]{0,31}",
            message = "must be 1 to 32 of A-Z, 0-9, _ or -")
        String code,
    @Schema(
            description = "IANA time zone the cutoffs are expressed in",
            example = "America/New_York")
        @NotNull
        @Size(min = 1, max = 64)
        String timeZone) {}
