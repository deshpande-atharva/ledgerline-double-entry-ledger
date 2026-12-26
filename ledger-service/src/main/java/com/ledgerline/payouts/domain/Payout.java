package com.ledgerline.payouts.domain;

import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.time.LocalDate;
import java.util.Optional;
import java.util.UUID;

/** A merchant payout as stored. */
public record Payout(
    UUID id,
    UUID ledgerId,
    UUID merchantId,
    CurrencyCode currency,
    LocalDate payoutDate,
    LocalDate expectedArrivalDate,
    PayoutStatus status,
    long amountMinor,
    int itemCount,
    String destinationToken,
    String destinationLast4,
    UUID payoutTransactionId,
    Optional<UUID> reversalTransactionId,
    Optional<UUID> payoutFileId,
    Optional<ReturnReason> returnReason,
    Instant createdAt,
    Optional<Instant> submittedAt,
    Optional<Instant> paidAt,
    Optional<Instant> returnedAt,
    Optional<Instant> canceledAt) {

  /** When the payout reached its current status. */
  public Instant statusAt() {
    return switch (status) {
      case CREATED -> createdAt;
      case SUBMITTED -> submittedAt.orElseThrow();
      case PAID -> paidAt.orElseThrow();
      case RETURNED -> returnedAt.orElseThrow();
      case CANCELED -> canceledAt.orElseThrow();
    };
  }
}
