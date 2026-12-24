package com.ledgerline.activity;

import java.time.Instant;
import java.util.List;
import java.util.UUID;

/**
 * Comparison of the active projection version with the payments recorded in PostgreSQL, from one
 * snapshot. A payment is compared only once the projection has applied every published event of it;
 * payments with events still to apply are counted as lagging, payments recorded before publication
 * started as unpublished. Lag is expected; a mismatch is not.
 */
public record ProjectionHealth(
    Instant checkedAt,
    int projectionVersion,
    int payments,
    int consistent,
    int lagging,
    int unpublished,
    List<Mismatch> mismatches) {

  public record Mismatch(UUID paymentId, String field, String expected, String actual) {}

  public boolean healthy() {
    return mismatches.isEmpty();
  }
}
