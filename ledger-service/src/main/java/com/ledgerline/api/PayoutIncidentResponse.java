package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.util.UUID;

record PayoutIncidentResponse(
    UUID id,
    UUID ledgerId,
    @Schema(description = "The payout written, when the write concerned one payout") UUID payoutId,
    @Schema(allowableValues = {"ASSEMBLE", "MARK_PAID", "MARK_RETURNED", "CANCEL", "RECORD_FILE"})
        String operation,
    String sqlState,
    @Schema(description = "The database's rejection message") String detail,
    String occurredAt,
    String resolvedAt,
    String resolutionNote) {}
