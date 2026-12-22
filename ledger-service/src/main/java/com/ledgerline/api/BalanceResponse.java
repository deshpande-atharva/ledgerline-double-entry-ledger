package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.UUID;

/**
 * Current balances carry posted, pending and available amounts and the balance version. Historical
 * balances (as of a version or an effective time) are derived from posted entries only, so they
 * carry only the posted amount and the point in time they describe.
 */
record BalanceResponse(
    UUID accountId,
    String currency,
    MoneyJson posted,
    @Schema(nullable = true) MoneyJson pending,
    @Schema(nullable = true) MoneyJson available,
    @Schema(nullable = true, description = "Balance version; present for current balances")
        Long version,
    @Schema(nullable = true) Long asOfVersion,
    @Schema(nullable = true) Instant asOfEffective) {}
