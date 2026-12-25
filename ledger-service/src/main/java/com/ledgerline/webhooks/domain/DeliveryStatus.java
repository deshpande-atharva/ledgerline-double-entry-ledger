package com.ledgerline.webhooks.domain;

import java.util.EnumSet;
import java.util.Map;
import java.util.Set;

/**
 * The life of a webhook delivery. A delivery is claimed for an attempt (DELIVERING under a lease),
 * then succeeds, waits for its next attempt, fails after its last attempt, or is canceled when its
 * endpoint is disabled. A lease that expires lets another worker claim the delivery again.
 * SUCCEEDED is final; FAILED and CANCELED change only by a manual redelivery, which starts a new
 * attempt cycle.
 */
public enum DeliveryStatus {
  PENDING,
  DELIVERING,
  SUCCEEDED,
  FAILED,
  CANCELED;

  private static final Map<DeliveryStatus, Set<DeliveryStatus>> ALLOWED =
      Map.of(
          PENDING, EnumSet.of(DELIVERING, CANCELED),
          DELIVERING, EnumSet.of(DELIVERING, SUCCEEDED, PENDING, FAILED, CANCELED),
          SUCCEEDED, EnumSet.noneOf(DeliveryStatus.class),
          FAILED, EnumSet.of(PENDING),
          CANCELED, EnumSet.of(PENDING));

  public boolean canMoveTo(DeliveryStatus next) {
    return ALLOWED.get(this).contains(next);
  }

  public boolean complete() {
    return this == SUCCEEDED || this == FAILED || this == CANCELED;
  }

  /** Whether a manual redelivery may restart this delivery. */
  public boolean redeliverable() {
    return this == FAILED || this == CANCELED;
  }
}
