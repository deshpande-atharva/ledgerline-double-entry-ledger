package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.Min;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;

@Schema(description = "Dead-letter records to republish: one partition, an inclusive offset range.")
record DeadLetterReplayRequest(
    @Schema(description = "The original topic, for example ledgerline.payments") @NotBlank
        String topic,
    @NotNull @Min(0) Integer partition,
    @NotNull @Min(0) Long fromOffset,
    @NotNull @Min(0) Long toOffset) {}
