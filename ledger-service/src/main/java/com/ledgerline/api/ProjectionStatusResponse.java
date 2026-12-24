package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;

record ProjectionStatusResponse(
    String projection,
    int activeVersion,
    @Schema(nullable = true) Integer buildingVersion,
    long lagEvents,
    long parkedEvents,
    boolean consumersEnabled) {}
