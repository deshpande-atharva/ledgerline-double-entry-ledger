package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import java.util.UUID;

@Schema(
    description =
        "A merchant's payout settings. The destination token is write-only and never returned.")
record PayoutSettingsResponse(
    UUID merchantId,
    UUID ledgerId,
    String currency,
    String schedule,
    String weeklyDay,
    String calendarCode,
    int payoutLagBusinessDays,
    MoneyJson minimumPayout,
    String destinationLast4,
    boolean payoutsEnabled,
    int walletHoldBusinessDays,
    @Schema(
            description =
                "INVALID after a payout to this destination was returned as closed, invalid or"
                    + " frozen; payouts resume once a new destination token is set",
            allowableValues = {"VALID", "INVALID"})
        String destinationStatus) {}
