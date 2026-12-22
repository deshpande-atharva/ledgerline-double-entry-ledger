package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.time.Instant;
import java.util.UUID;

record AuthorizeHoldRequest(
    @Schema(
            description =
                "Account debited when the hold is captured; its available balance drops now")
        @NotNull
        UUID sourceAccountId,
    @Schema(description = "Account credited when the hold is captured") @NotNull
        UUID destinationAccountId,
    @NotNull @Valid MoneyJson amount,
    @Schema(description = "When the hold expires; in the future and within the configured maximum")
        @NotNull
        Instant expiresAt,
    @Size(max = 500) String description,
    @Schema(description = "Reference in an external system, used by reconciliation")
        @Size(min = 1, max = 128)
        String externalReference) {}
