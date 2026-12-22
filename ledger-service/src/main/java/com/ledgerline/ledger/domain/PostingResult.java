package com.ledgerline.ledger.domain;

import java.time.Instant;
import java.util.Map;

/** The committed transaction and the resulting balance of every account it touched. */
public record PostingResult(
    TransactionId transactionId,
    long bookingSeq,
    Instant effectiveAt,
    Map<AccountId, BalanceSnapshot> balances) {

  public PostingResult {
    balances = Map.copyOf(balances);
  }
}
