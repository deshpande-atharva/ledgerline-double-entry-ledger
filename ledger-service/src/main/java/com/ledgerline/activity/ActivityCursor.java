package com.ledgerline.activity;

import java.time.Instant;
import java.util.UUID;

/** Position after an activity item, in the order (occurredAt, paymentId, aggregateVersion). */
public record ActivityCursor(Instant occurredAt, UUID paymentId, long aggregateVersion) {}
