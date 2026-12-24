package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;

record RefundPaymentRequest(
    @Schema(
            description =
                "Amount to refund, in the payment's currency; at most what is left of the captured"
                    + " amount after refunds that have not failed")
        @NotNull
        @Valid
        MoneyJson amount,
    @Schema(description = "Why the payment is refunded") @NotBlank @Size(max = 500)
        String reason) {}
