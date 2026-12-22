package com.ledgerline.api;

import com.ledgerline.ledger.domain.Direction;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotNull;
import java.util.UUID;

record EntryRequest(
    @NotNull UUID accountId, @NotNull Direction direction, @NotNull @Valid MoneyJson amount) {}
