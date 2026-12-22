package com.ledgerline.ledger.domain;

import java.util.List;
import java.util.OptionalLong;

/**
 * One page of an account's entries in account-version order. {@code nextAfterVersion} is the last
 * version on this page when more entries may follow.
 */
public record EntryPage(List<LedgerEntry> entries, OptionalLong nextAfterVersion) {

  public EntryPage {
    entries = List.copyOf(entries);
  }
}
