package com.ledgerline.api;

import com.ledgerline.ledger.domain.PeriodStatus;
import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.List;
import java.util.UUID;

record PeriodResponse(
    UUID id,
    UUID ledgerId,
    @Schema(description = "Inclusive start") Instant startsAt,
    @Schema(description = "Exclusive end") Instant endsAt,
    PeriodStatus status,
    @Schema(nullable = true) Instant closedAt,
    @Schema(nullable = true) UUID closedBy,
    @Schema(
            nullable = true,
            description =
                "For a closed period read individually: each account's cumulative posted sums of"
                    + " entries effective before endsAt")
        List<ClosingBalanceResponse> closingBalances) {

  record ClosingBalanceResponse(UUID accountId, MoneyJson postedDebits, MoneyJson postedCredits) {}
}
