package com.ledgerline.ledger.domain;

import java.util.List;
import java.util.Map;

/**
 * The outcome of applying a posting to current balances: the entries to append, each with the
 * account version it produces, and the resulting balance of every affected account.
 */
public record PostingPlan(List<PlannedEntry> entries, Map<AccountId, AccountBalance> newBalances) {

  public PostingPlan {
    entries = List.copyOf(entries);
    newBalances = Map.copyOf(newBalances);
  }

  public record PlannedEntry(EntryLine line, long accountVersion) {}
}
