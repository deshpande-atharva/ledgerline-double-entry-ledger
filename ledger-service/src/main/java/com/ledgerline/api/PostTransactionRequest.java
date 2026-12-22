package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.time.Instant;
import java.util.List;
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
        List<@NotNull EntryRequest> entries) {

  static final int MAX_ENTRIES = 100;
  static final int MAX_METADATA_BYTES = 4096;
}
