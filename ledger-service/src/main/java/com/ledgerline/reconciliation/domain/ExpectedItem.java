package com.ledgerline.reconciliation.domain;

import java.time.LocalDate;
import java.util.UUID;

/** A settlement item of a closed batch, as a report line is expected to show it. */
public record ExpectedItem(
    UUID itemId,
    UUID batchId,
    String currency,
    LocalDate settlementDate,
    long grossMinor,
    long feeMinor,
    long netMinor) {}
