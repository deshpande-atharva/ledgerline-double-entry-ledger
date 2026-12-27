package com.ledgerline.approvals.domain;

import java.time.Instant;
import java.util.List;
import java.util.Objects;
import java.util.Optional;
import java.util.UUID;

/**
 * The adjustment an ADJUSTMENT or WRITE_OFF request posts when approved: its entries in minor
 * units, description, optional effective time (the execution time when absent), external reference
 * and the transaction it corrects.
 */
public record AdjustmentProposal(
    String description,
    Optional<Instant> effectiveAt,
    Optional<String> externalReference,
    Optional<UUID> adjustsTransactionId,
    List<Line> entries) {

  public static final int MAX_ENTRIES = 100;

  /** One entry: a debit or credit of a positive amount in minor units. */
  public record Line(UUID accountId, String direction, long amountMinor, String currency) {
    public Line {
      Objects.requireNonNull(accountId, "accountId");
      Objects.requireNonNull(direction, "direction");
      Objects.requireNonNull(currency, "currency");
      if (!direction.equals("DEBIT") && !direction.equals("CREDIT")) {
        throw new IllegalArgumentException("direction must be DEBIT or CREDIT");
      }
      if (amountMinor <= 0) {
        throw new IllegalArgumentException("an entry amount must be positive");
      }
    }
  }

  public AdjustmentProposal {
    Objects.requireNonNull(effectiveAt, "effectiveAt");
    Objects.requireNonNull(externalReference, "externalReference");
    Objects.requireNonNull(adjustsTransactionId, "adjustsTransactionId");
    entries = List.copyOf(entries);
    if (entries.size() < 2 || entries.size() > MAX_ENTRIES) {
      throw new ApprovalException(
          ApprovalErrorCode.INVALID_APPROVAL_REQUEST,
          "an adjustment has 2 to " + MAX_ENTRIES + " entries");
    }
  }
}
