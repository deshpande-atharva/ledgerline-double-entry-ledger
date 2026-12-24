package com.ledgerline.activity;

import java.util.List;
import java.util.Optional;

/**
 * A page of a merchant's activity from the active projection version, with the number of payment
 * events published but not yet applied to it.
 */
public record ActivityPage(
    List<ActivityItem> items,
    Optional<ActivityCursor> next,
    int projectionVersion,
    long lagEvents) {}
