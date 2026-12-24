package com.ledgerline.api;

import java.time.Instant;
import java.util.List;
import java.util.UUID;

record ProjectionHealthResponse(
    String projection,
    Instant checkedAt,
    int projectionVersion,
    boolean healthy,
    int payments,
    int consistent,
    int lagging,
    int unpublished,
    List<Mismatch> mismatches) {

  record Mismatch(UUID paymentId, String field, String expected, String actual) {}
}
