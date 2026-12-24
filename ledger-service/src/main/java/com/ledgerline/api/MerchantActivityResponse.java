package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.List;
import java.util.UUID;

@Schema(
    description =
        "A page of a merchant's payment activity, read from a projection built from events. It is"
            + " eventually consistent with the payments themselves; lagEvents counts published"
            + " payment events not yet applied.")
record MerchantActivityResponse(
    UUID merchantId,
    int projectionVersion,
    long lagEvents,
    List<Item> items,
    @Schema(nullable = true) String nextCursor) {

  record Item(
      UUID eventId,
      UUID paymentId,
      long paymentVersion,
      String eventType,
      @Schema(nullable = true) UUID refundId,
      @Schema(nullable = true) String refundStatus,
      @Schema(nullable = true) MoneyJson refundAmount,
      @Schema(nullable = true) String fromStatus,
      String status,
      String cause,
      String method,
      MoneyJson amount,
      @Schema(nullable = true) MoneyJson capturedAmount,
      @Schema(nullable = true) MoneyJson fee,
      MoneyJson refunded,
      Instant occurredAt) {}
}
