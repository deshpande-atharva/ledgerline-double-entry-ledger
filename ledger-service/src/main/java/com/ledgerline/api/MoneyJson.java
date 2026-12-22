package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;

/**
 * A money amount as a decimal string in major units plus an ISO 4217 code, for example {@code
 * {"amount":"12.34","currency":"USD"}}. The amount must be a JSON string, never a number.
 */
@Schema(description = "Money as a decimal string in major units and an ISO 4217 currency code")
record MoneyJson(
    @Schema(
            description =
                "Decimal string with at most the currency's minor-unit digits; JSON numbers are"
                    + " rejected",
            example = "12.34",
            pattern = "^-?(0|[1-9][0-9]*)(\\.[0-9]+)?$")
        @NotNull
        @Pattern(
            regexp = "-?(0|[1-9][0-9]*)(\\.[0-9]+)?",
            message = "must be a plain decimal string")
        String amount,
    @Schema(description = "ISO 4217 currency code", example = "USD")
        @NotNull
        @Pattern(regexp = "[A-Z]{3}", message = "must be a three-letter ISO 4217 code")
        String currency) {}
