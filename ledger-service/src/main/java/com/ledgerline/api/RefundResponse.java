package com.ledgerline.api;

import com.ledgerline.payments.domain.RefundStatus;
import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.UUID;

record RefundResponse(
    UUID id,
    UUID paymentId,
    UUID ledgerId,
    MoneyJson amount,
    String reason,
    @Schema(
            description =
                "PROCESSING: the processor request is outstanding; UNKNOWN: the processor may have"
                    + " refunded and the outcome is being resolved with it. Both keep the amount"
                    + " reserved. Only SUCCEEDED has a ledger effect; FAILED releases the amount")
        RefundStatus status,
    @Schema(nullable = true, description = "The REFUND ledger transaction, once SUCCEEDED")
        UUID refundTransactionId,
    UUID createdBy,
    Instant createdAt,
    @Schema(nullable = true) Instant completedAt) {}
