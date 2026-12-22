package com.ledgerline.api;

import com.ledgerline.ledger.domain.LedgerEntry;
import com.ledgerline.ledger.domain.LedgerTransaction;
import org.springframework.stereotype.Component;
import tools.jackson.databind.json.JsonMapper;

/** Maps ledger objects to API representations. */
@Component
class ApiViews {

  private final MoneyFormat money;
  private final JsonMapper json;

  ApiViews(MoneyFormat money, JsonMapper json) {
    this.money = money;
    this.json = json;
  }

  TransactionResponse transaction(LedgerTransaction t) {
    return new TransactionResponse(
        t.id().value(),
        t.ledgerId().value(),
        t.status(),
        t.description(),
        t.externalReference(),
        t.metadataJson() == null ? null : json.readTree(t.metadataJson()),
        t.effectiveAt(),
        t.createdAt(),
        t.bookingSeq(),
        t.createdBy().value(),
        t.entries().stream().map(this::entry).toList());
  }

  EntryResponse entry(LedgerEntry e) {
    return new EntryResponse(
        e.transactionId().value(),
        e.accountId().value(),
        e.direction(),
        money.format(e.amount()),
        e.status(),
        e.accountVersion(),
        e.effectiveAt());
  }
}
