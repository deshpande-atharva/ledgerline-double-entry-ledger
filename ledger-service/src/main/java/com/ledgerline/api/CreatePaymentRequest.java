package com.ledgerline.api;

import com.ledgerline.payments.domain.CaptureMode;
import com.ledgerline.payments.domain.PaymentMethod;
import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.util.UUID;

record CreatePaymentRequest(
    @NotNull UUID merchantId,
    @Schema(description = "Amount to authorize, in the merchant's currency") @NotNull @Valid
        MoneyJson amount,
    @NotNull PaymentMethod method,
    @Schema(
            description =
                "CARD only: a simulated card token, tok_ followed by letters, digits or"
                    + " underscores. Never a card number.",
            example = "tok_visa_ok")
        @Size(min = 5, max = 128)
        String cardToken,
    @Schema(description = "WALLET only: the wallet account the payment is drawn from")
        UUID walletAccountId,
    @Schema(description = "AUTOMATIC captures in full once authorized; MANUAL waits for a capture")
        @NotNull
        CaptureMode captureMode,
    @Size(max = 500) String description,
    @Schema(description = "Reference in an external system, used by reconciliation")
        @Size(min = 1, max = 128)
        String externalReference) {}
