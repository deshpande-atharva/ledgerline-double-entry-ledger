package com.ledgerline.ledger.domain;

import java.time.Instant;
import java.util.List;
import java.util.Objects;

/** A stored transaction with its entries, as read back from the journal. */
public record LedgerTransaction(
    TransactionId id,
    LedgerId ledgerId,
    TransactionStatus status,
    String description,
    String externalReference,
    String metadataJson,
    Instant effectiveAt,
    Instant createdAt,
    long bookingSeq,
    PrincipalId createdBy,
    List<LedgerEntry> entries) {

  public LedgerTransaction {
    Objects.requireNonNull(id, "id");
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(status, "status");
    Objects.requireNonNull(effectiveAt, "effectiveAt");
    Objects.requireNonNull(createdAt, "createdAt");
    Objects.requireNonNull(createdBy, "createdBy");
    entries = List.copyOf(entries);
  }
}
