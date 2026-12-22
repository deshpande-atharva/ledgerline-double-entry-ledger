package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.UUID;

record FxConversionResponse(
    UUID id,
    UUID ledgerId,
    @Schema(description = "The FX_CONVERSION transaction that posted the four legs")
        UUID transactionId,
    UUID sourceAccountId,
    UUID targetAccountId,
    MoneyJson sourceAmount,
    @Schema(description = "The unrounded target rounded HALF_EVEN to a whole minor unit")
        MoneyJson targetAmount,
    @Schema(description = "Target currency units per one source currency unit", example = "1.0845")
        String rate,
    @Schema(
            description =
                "Exact converted amount in target minor units before rounding, as a decimal string",
            example = "1084.5")
        String unroundedTargetMinor,
    @Schema(description = "Rounding applied to the unrounded target", example = "HALF_EVEN")
        String roundingMode,
    @Schema(
            description =
                "Unrounded minus rounded target, in target minor units; at most 0.5 in magnitude."
                    + " Recorded, not posted",
            example = "0.5")
        String residualMinor,
    String rateSource,
    String quoteReference,
    UUID createdBy,
    Instant createdAt) {}
