package com.ledgerline.api;

import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;

record ReturnPayoutRequest(
    @Schema(
            description = "Why the bank returned the payout",
            example = "ACCOUNT_CLOSED",
            allowableValues = {
              "ACCOUNT_CLOSED",
              "INVALID_DESTINATION",
              "DESTINATION_FROZEN",
              "OTHER"
            })
        @NotNull
        @Pattern(
            regexp = "ACCOUNT_CLOSED|INVALID_DESTINATION|DESTINATION_FROZEN|OTHER",
            message = "must be ACCOUNT_CLOSED, INVALID_DESTINATION, DESTINATION_FROZEN or OTHER")
        String reason) {}
