package com.ledgerline.ledger.domain;

import java.time.Instant;
import java.util.List;
import java.util.Objects;
import java.util.Optional;

/** A stored transaction with its entries, as read back from the journal. */
public record LedgerTransaction(
    TransactionId id,
    LedgerId ledgerId,
    TransactionStatus status,
    TransactionKind kind,
    String description,
    String externalReference,
    String metadataJson,
    Instant effectiveAt,
    Instant createdAt,
    long bookingSeq,
    PrincipalId createdBy,
    Optional<TransactionId> reversesTransactionId,
    Optional<TransactionId> adjustsTransactionId,
    Optional<String> reason,
    List<LedgerEntry> entries) {

  public LedgerTransaction {
    Objects.requireNonNull(id, "id");
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(status, "status");
    Objects.requireNonNull(kind, "kind");
    Objects.requireNonNull(effectiveAt, "effectiveAt");
    Objects.requireNonNull(createdAt, "createdAt");
    Objects.requireNonNull(createdBy, "createdBy");
    Objects.requireNonNull(reversesTransactionId, "reversesTransactionId");
    Objects.requireNonNull(adjustsTransactionId, "adjustsTransactionId");
    Objects.requireNonNull(reason, "reason");
    entries = List.copyOf(entries);
  }
}
