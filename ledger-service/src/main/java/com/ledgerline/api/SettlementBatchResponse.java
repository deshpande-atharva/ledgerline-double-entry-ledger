package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;

@Schema(
    description =
        "A settlement batch. Totals, the closing principal and closedAt are present once CLOSED;"
            + " settlementTransactionId is absent when the batch moved no money. items and"
            + " nextItemsCursor are null in listings and set when one batch is read.")
record SettlementBatchResponse(
    UUID id,
    UUID ledgerId,
    String integration,
    UUID processorId,
    String currency,
    LocalDate settlementDate,
    String status,
    MoneyJson gross,
    MoneyJson processorFee,
    MoneyJson net,
    Integer itemCount,
    UUID settlementTransactionId,
    UUID closedBy,
    Instant createdAt,
    Instant closedAt,
    List<SettlementItemResponse> items,
    String nextItemsCursor) {}
