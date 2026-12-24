package com.ledgerline.consumer;

/** What a consumer did with one received event. */
public enum ConsumeOutcome {
  /** Applied, together with any parked events it unblocked. */
  APPLIED,
  /** Already in the inbox or parked: a redelivery, with no effect. */
  DUPLICATE,
  /** A version at or below the one already applied, under a different event id: recorded only. */
  STALE,
  /** Ahead of a missing version of its aggregate: parked until the gap fills. */
  PARKED
}
