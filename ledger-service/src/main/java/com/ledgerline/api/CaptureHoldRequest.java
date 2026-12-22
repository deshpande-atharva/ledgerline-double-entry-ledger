package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotNull;

record CaptureHoldRequest(
    @Schema(description = "Amount to capture, at most the authorized amount; the rest is released")
        @NotNull
        @Valid
        MoneyJson amount) {}
