package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.Size;

record ResolvePayoutIncidentRequest(
    @Schema(description = "What was found and done", example = "Repaired by migration V31")
        @NotBlank
        @Size(max = 500)
        String note) {}
