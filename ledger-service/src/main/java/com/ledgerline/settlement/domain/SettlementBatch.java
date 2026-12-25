package com.ledgerline.settlement.domain;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.time.LocalDate;
import java.util.Optional;
import java.util.UUID;

/**
 * The items of one integration, ledger, currency and settlement date. Totals, the SETTLEMENT
 * transaction and the closing principal are present once CLOSED; a closed batch with no movement
 * has no transaction.
 */
public record SettlementBatch(
    UUID id,
    UUID integrationId,
    String integrationCode,
    LedgerId ledgerId,
    UUID processorId,
    CurrencyCode currency,
    LocalDate settlementDate,
    SettlementBatchStatus status,
    Optional<Totals> totals,
    Optional<TransactionId> settlementTransactionId,
    Optional<PrincipalId> closedBy,
    Instant createdAt,
    Optional<Instant> closedAt) {

  /** Signed gross, non-negative fee, signed net = gross - fee, and the item count. */
  public record Totals(long grossMinor, long feeMinor, long netMinor, int itemCount) {}
}
