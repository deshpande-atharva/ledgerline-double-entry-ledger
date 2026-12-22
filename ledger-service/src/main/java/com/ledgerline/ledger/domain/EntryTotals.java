package com.ledgerline.ledger.domain;

/**
 * Sums of an account's entries computed from the journal, independently of its balance row. {@code
 * entryCount} counts entries of every status and {@code discardedCount} the discarded ones: each
 * entry advanced the account's version once when it was appended, and once more if it was later
 * discarded.
 */
public record EntryTotals(
    AccountId accountId, BalanceSums sums, long entryCount, long discardedCount, long maxVersion) {

  /** The balance version the account must have: one step per append and per discard. */
  public long expectedVersion() {
    return entryCount + discardedCount;
  }
}
