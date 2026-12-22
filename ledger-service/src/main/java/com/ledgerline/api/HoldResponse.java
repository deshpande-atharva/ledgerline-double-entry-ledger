package com.ledgerline.api;

import com.ledgerline.ledger.domain.HoldState;
import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.UUID;

record HoldResponse(
    UUID id,
    UUID ledgerId,
    HoldState state,
    UUID sourceAccountId,
    UUID destinationAccountId,
    MoneyJson authorizedAmount,
    @Schema(nullable = true) MoneyJson capturedAmount,
    @Schema(description = "The PENDING transaction that reserves the funds; ARCHIVED once closed")
        UUID authorizationTransactionId,
    @Schema(nullable = true, description = "The POSTED transaction created by capture")
        UUID captureTransactionId,
    Instant expiresAt,
    UUID createdBy,
    @Schema(nullable = true, description = "Key that closed the hold; the system key for expiry")
        UUID closedBy,
    Instant createdAt,
    @Schema(nullable = true) Instant closedAt) {}
