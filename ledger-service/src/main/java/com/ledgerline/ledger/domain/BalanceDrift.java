package com.ledgerline.ledger.domain;

/** An account whose materialized balance row disagrees with the sums of its entries. */
public record BalanceDrift(
    AccountId accountId,
    BalanceSums materialized,
    long materializedVersion,
    BalanceSums fromEntries,
    long maxEntryVersion) {}
