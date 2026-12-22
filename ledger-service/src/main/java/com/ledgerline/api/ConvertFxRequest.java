package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.time.Instant;
import java.util.UUID;

record ConvertFxRequest(
    @Schema(description = "Account debited the source amount, in the source currency") @NotNull
        UUID sourceAccountId,
    @Schema(description = "Account credited the converted amount, in another currency") @NotNull
        UUID targetAccountId,
    @Schema(description = "Amount to convert, in the source account's currency") @NotNull @Valid
        MoneyJson sourceAmount,
    @Schema(
            description =
                "Target currency units per one source currency unit, as a plain decimal string"
                    + " with at most 12 fractional digits; JSON numbers, signs, exponents and zero"
                    + " are rejected",
            example = "1.0845")
        @NotNull
        String rate,
    @Schema(description = "Where the rate came from, for example a treasury desk or provider")
        @NotNull
        @Size(min = 1, max = 64)
        String rateSource,
    @Schema(description = "Identifier of the quote the rate was taken from")
        @NotNull
        @Size(min = 1, max = 128)
        String quoteReference,
    @Size(max = 500) String description,
    @Schema(description = "Reference in an external system, used by reconciliation")
        @Size(min = 1, max = 128)
        String externalReference,
    @Schema(description = "Effective time; defaults to now. Must lie in an open period")
        Instant effectiveAt) {}
