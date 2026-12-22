package com.ledgerline.ledger.domain;

import java.util.Objects;

/** A pending entry that was discarded, as reported by the database. */
public record DiscardedEntry(AccountId accountId, Direction direction, long amountMinor) {

  public DiscardedEntry {
    Objects.requireNonNull(accountId, "accountId");
    Objects.requireNonNull(direction, "direction");
    if (amountMinor <= 0) {
      throw new IllegalArgumentException("Entry amount must be positive: " + amountMinor);
    }
  }
}
