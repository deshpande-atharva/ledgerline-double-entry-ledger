package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotNull;
import java.time.Instant;

record OpenPeriodRequest(
    @Schema(description = "Inclusive start") @NotNull Instant startsAt,
    @Schema(description = "Exclusive end") @NotNull Instant endsAt) {}
