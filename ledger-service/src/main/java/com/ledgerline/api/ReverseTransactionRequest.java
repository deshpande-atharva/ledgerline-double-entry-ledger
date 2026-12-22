package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.Size;
import java.time.Instant;

record ReverseTransactionRequest(
    @Size(max = 500) String description,
    @Schema(
            description =
                "Effective time of the reversal; defaults to now. Must lie in an open period and"
                    + " not before the reversed transaction's effective time")
        Instant effectiveAt) {}
