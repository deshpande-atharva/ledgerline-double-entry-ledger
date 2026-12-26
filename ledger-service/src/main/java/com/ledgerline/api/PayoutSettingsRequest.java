package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;

record PayoutSettingsRequest(
    @Schema(description = "DAILY or WEEKLY", example = "DAILY")
        @NotNull
        @Pattern(regexp = "DAILY|WEEKLY", message = "must be DAILY or WEEKLY")
        String schedule,
    @Schema(
            description =
                "Day of the week of a WEEKLY schedule (MONDAY to SUNDAY); omit for DAILY. A"
                    + " holiday or weekend on that day moves the payout to the next business day.",
            example = "FRIDAY")
        @Pattern(
            regexp = "MONDAY|TUESDAY|WEDNESDAY|THURSDAY|FRIDAY|SATURDAY|SUNDAY",
            message = "must be a day of the week in capitals")
        String weeklyDay,
    @Schema(description = "Business calendar code", example = "US-NY") @NotNull String calendarCode,
    @Schema(
            description = "Business days from the payout date to the expected arrival, 0 to 10",
            example = "1")
        Integer payoutLagBusinessDays,
    @Schema(
            description =
                "Smallest payout; defaults to one major unit of the merchant's currency. Smaller"
                    + " sums carry forward to the next payout date.")
        @Valid
        MoneyJson minimumPayout,
    @Schema(
            description =
                "Synthetic destination token: dtok_ followed by 24 lowercase letters or digits."
                    + " Bank account and routing numbers are never accepted. Write-only.",
            example = "dtok_0123456789abcdefghijklmn")
        @NotNull
        String destinationToken,
    @Schema(description = "Last four digits shown for the destination", example = "6789") @NotNull
        String destinationLast4,
    @Schema(description = "A disabled merchant accrues payable items but is never paid") @NotNull
        Boolean payoutsEnabled,
    @Schema(
            description =
                "Business days a wallet capture, fee or refund waits before it is payable, 0 to"
                    + " 30; defaults to 2",
            example = "2")
        Integer walletHoldBusinessDays) {}
