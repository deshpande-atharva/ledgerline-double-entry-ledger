package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;

record CreateMerchantRequest(
    @Schema(description = "Code unique within the ledger", example = "ACME")
        @NotNull
        @Pattern(
            regexp = "[A-Z0-9][A-Z0-9_-]{0,31}",
            message = "must be 1 to 32 of A-Z, 0-9, _ or -")
        String code,
    @NotNull @Size(min = 1, max = 200) String name,
    @Schema(description = "Currency the merchant is paid in", example = "USD")
        @NotNull
        @Pattern(regexp = "[A-Z]{3}", message = "must be a three-letter ISO 4217 code")
        String currency,
    @Schema(description = "Fee in basis points of each captured amount, rounded half-even")
        @NotNull
        @Min(0)
        @Max(10_000)
        Integer feeBps,
    @Schema(description = "Fixed fee added to each capture, in the merchant's currency")
        @NotNull
        @Valid
        MoneyJson feeFixed) {}
