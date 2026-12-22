package com.ledgerline.api;

import com.ledgerline.ledger.domain.TransactionKind;
import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.time.Instant;
import java.util.List;
import java.util.UUID;
import tools.jackson.databind.node.ObjectNode;

record PostTransactionRequest(
    @Size(max = 500) String description,
    @Schema(description = "Effective time; defaults to the time of posting") Instant effectiveAt,
    @Schema(description = "Reference in an external system, used by reconciliation")
        @Size(min = 1, max = 128)
        String externalReference,
    @Schema(description = "Free-form JSON object, at most 4096 bytes when serialized compactly")
        ObjectNode metadata,
    @NotNull @Size(max = PostTransactionRequest.MAX_ENTRIES) @Valid
        List<@NotNull EntryRequest> entries,
    @Schema(
            description =
                "STANDARD (default) or ADJUSTMENT. Other kinds are created by their own"
                    + " operations and are rejected here with TRANSACTION_KIND_NOT_ALLOWED")
        TransactionKind kind,
    @Schema(
            description =
                "Why the adjustment is made; required for, and only allowed on, ADJUSTMENT")
        @Size(max = 500)
        String reason,
    @Schema(description = "Transaction of the same ledger that this adjustment corrects")
        UUID adjustsTransactionId) {

  static final int MAX_ENTRIES = 100;
  static final int MAX_METADATA_BYTES = 4096;
}
