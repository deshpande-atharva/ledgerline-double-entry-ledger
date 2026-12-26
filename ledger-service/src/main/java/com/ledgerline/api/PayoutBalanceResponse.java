package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.util.UUID;

@Schema(
    description =
        "What a merchant is owed. eligibleNow: unpaid payable items eligible today (card items"
            + " whose settlement batch closed, wallet items past their hold). pendingEligibility:"
            + " unpaid items not eligible yet. inTransit: CREATED and SUBMITTED payouts. Eligible"
            + " and pending are signed sums; refunds and fees reduce them.")
record PayoutBalanceResponse(
    UUID merchantId,
    UUID ledgerId,
    MoneyJson eligibleNow,
    int eligibleItems,
    MoneyJson pendingEligibility,
    int pendingItems,
    MoneyJson inTransit,
    boolean payoutsEnabled) {}
