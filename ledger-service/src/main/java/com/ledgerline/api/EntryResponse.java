package com.ledgerline.api;

import com.ledgerline.ledger.domain.Direction;
import com.ledgerline.ledger.domain.EntryStatus;
import java.time.Instant;
import java.util.UUID;

record EntryResponse(
    UUID transactionId,
    UUID accountId,
    Direction direction,
    MoneyJson amount,
    EntryStatus status,
    long accountVersion,
    Instant effectiveAt) {}
