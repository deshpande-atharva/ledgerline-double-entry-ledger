package com.ledgerline.api;

import com.ledgerline.ledger.domain.TransactionStatus;
import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.List;
import java.util.UUID;
import tools.jackson.databind.JsonNode;

record TransactionResponse(
    UUID id,
    UUID ledgerId,
    TransactionStatus status,
    @Schema(nullable = true) String description,
    @Schema(nullable = true) String externalReference,
    @Schema(nullable = true, description = "Free-form JSON object") JsonNode metadata,
    Instant effectiveAt,
    Instant createdAt,
    long bookingSeq,
    @Schema(description = "Id of the API key that posted the transaction") UUID createdBy,
    List<EntryResponse> entries) {}
