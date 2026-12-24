package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.UUID;

record ProjectionRebuildResponse(
    UUID id,
    String projection,
    int projectionVersion,
    @Schema(allowableValues = {"BUILDING", "SWITCHED", "ABANDONED"}) String status,
    Instant startedAt,
    @Schema(nullable = true) Instant finishedAt) {}
