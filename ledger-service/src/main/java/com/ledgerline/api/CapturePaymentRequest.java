package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotNull;

record CapturePaymentRequest(
    @Schema(description = "Amount to capture, at most the authorized amount; captured once")
        @NotNull
        @Valid
        MoneyJson amount) {}
