package com.ledgerline.activity;

import java.util.Optional;

/**
 * The merchant activity projection's versions and progress. {@code lagEvents} counts payment events
 * published to Kafka but not yet in the active version's inbox; {@code parkedEvents} counts events
 * the active version holds until an earlier version of their payment arrives.
 */
public record ProjectionStatus(
    String projection,
    int activeVersion,
    Optional<Integer> buildingVersion,
    long lagEvents,
    long parkedEvents,
    boolean consumersEnabled) {}
