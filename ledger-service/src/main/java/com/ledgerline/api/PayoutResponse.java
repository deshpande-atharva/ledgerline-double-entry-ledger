package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;

@Schema(
    description =
        "A merchant payout. items and nextItemsCursor are set only when one payout is read; the"
            + " destination token is never returned.")
record PayoutResponse(
    UUID id,
    UUID ledgerId,
    UUID merchantId,
    String status,
    MoneyJson amount,
    int itemCount,
    LocalDate payoutDate,
    LocalDate expectedArrivalDate,
    String destinationLast4,
    UUID payoutTransactionId,
    UUID reversalTransactionId,
    UUID payoutFileId,
    String returnReason,
    Instant createdAt,
    Instant submittedAt,
    Instant paidAt,
    Instant returnedAt,
    Instant canceledAt,
    List<Item> items,
    String nextItemsCursor) {

  @Schema(
      description =
          "A source transaction paid by the payout and the signed amount it moved on the merchant"
              + " payable. Inactive once the payout is canceled or returned.")
  record Item(
      UUID id,
      UUID sourceTransactionId,
      String movement,
      MoneyJson merchantAmount,
      boolean active) {}
}
