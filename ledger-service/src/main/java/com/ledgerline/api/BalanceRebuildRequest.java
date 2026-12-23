package com.ledgerline.api;

import com.ledgerline.ledger.domain.BalanceRebuild;
import io.swagger.v3.oas.annotations.media.Schema;

record BalanceRebuildRequest(
    @Schema(
            description =
                "VERIFY (the default) reports differences and changes nothing; REPAIR rewrites the"
                    + " balance rows that differ and is rejected when none does",
            nullable = true)
        BalanceRebuild.Mode mode) {}
