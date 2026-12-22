package com.ledgerline.ledger.domain;

/**
 * Sums of an account's entries computed from the journal, independently of its balance row. {@code
 * entryCount} counts entries of every status, since each entry advanced the account's version once.
 */
public record EntryTotals(
    AccountId accountId, BalanceSums sums, long entryCount, long maxVersion) {}
