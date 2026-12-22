package com.ledgerline.api;

import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.NormalBalance;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Pattern;
import jakarta.validation.constraints.Size;

record CreateAccountRequest(
    @NotNull
        @Pattern(
            regexp = "[A-Z0-9][A-Z0-9_.-]{0,63}",
            message = "must be 1 to 64 of A-Z, 0-9, '_', '.', '-', starting with a letter or digit")
        String code,
    @NotBlank @Size(max = 200) String name,
    @NotNull AccountType type,
    @NotNull NormalBalance normalBalance,
    @NotNull @Pattern(regexp = "[A-Z]{3}", message = "must be a three-letter ISO 4217 code")
        String currency,
    @NotNull Boolean allowNegative) {}
