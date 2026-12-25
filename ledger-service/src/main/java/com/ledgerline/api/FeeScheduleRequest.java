package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.Valid;
import jakarta.validation.constraints.Max;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;

record FeeScheduleRequest(
    @Schema(description = "Basis points of each item's absolute gross", example = "180")
        @NotNull
        @Min(0)
        @Max(10000)
        Integer feeBps,
    @Schema(description = "Fixed fee per item, in the schedule's currency") @NotNull @Valid
        MoneyJson feeFixed,
    @Schema(
            description =
                "NONE: refunds carry no processor fee and the refunded capture's fee is not"
                    + " returned. CHARGE: refunds are charged the schedule.",
            example = "NONE")
        @NotNull
        @Pattern(regexp = "NONE|CHARGE", message = "must be NONE or CHARGE")
        String refundFeePolicy) {}
