package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import java.time.LocalDate;
import java.util.UUID;

record PayoutJobRequest(
    @Schema(
            description =
                "ASSEMBLY assembles the date's payouts; FILE records, submits and writes the"
                    + " date's next payout file",
            example = "ASSEMBLY")
        @NotNull
        @Pattern(regexp = "ASSEMBLY|FILE", message = "must be ASSEMBLY or FILE")
        String job,
    @NotNull UUID ledgerId,
    @Schema(example = "USD")
        @NotNull
        @Pattern(regexp = "[A-Z]{3}", message = "must be a three-letter ISO 4217 code")
        String currency,
    @Schema(description = "Payout date; not after today (UTC)", example = "2026-12-28") @NotNull
        LocalDate payoutDate) {}
