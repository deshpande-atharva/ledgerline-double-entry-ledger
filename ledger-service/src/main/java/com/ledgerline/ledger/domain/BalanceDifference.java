package com.ledgerline.ledger.domain;

import java.util.Objects;

/**
 * An account whose materialized balance row differs from the balance rebuilt from its entries. The
 * rebuilt version is one step per entry appended and per pending entry discarded.
 */
public record BalanceDifference(
    AccountId accountId,
    BalanceSums materialized,
    long materializedVersion,
    BalanceSums rebuilt,
    long rebuiltVersion) {

  public BalanceDifference {
    Objects.requireNonNull(accountId, "accountId");
    Objects.requireNonNull(materialized, "materialized");
    Objects.requireNonNull(rebuilt, "rebuilt");
  }
}
