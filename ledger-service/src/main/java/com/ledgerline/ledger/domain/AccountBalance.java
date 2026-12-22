package com.ledgerline.ledger.domain;

import java.util.Objects;

/** An account's materialized sums at a given balance version. */
public record AccountBalance(AccountId accountId, BalanceSums sums, long version) {

  public AccountBalance {
    Objects.requireNonNull(accountId, "accountId");
    Objects.requireNonNull(sums, "sums");
    if (version < 0) {
      throw new IllegalArgumentException("Version must not be negative: " + version);
    }
  }
}
