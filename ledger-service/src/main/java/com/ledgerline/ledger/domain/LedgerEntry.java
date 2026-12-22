package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.Money;
import java.time.Instant;
import java.util.Objects;

/** A stored journal entry. */
public record LedgerEntry(
    TransactionId transactionId,
    AccountId accountId,
    Direction direction,
    Money amount,
    EntryStatus status,
    long accountVersion,
    Instant effectiveAt) {

  public LedgerEntry {
    Objects.requireNonNull(transactionId, "transactionId");
    Objects.requireNonNull(accountId, "accountId");
    Objects.requireNonNull(direction, "direction");
    Objects.requireNonNull(amount, "amount");
    Objects.requireNonNull(status, "status");
    Objects.requireNonNull(effectiveAt, "effectiveAt");
  }
}
