package com.ledgerline.reconciliation.domain;

import java.util.UUID;

/** Bank cash moved by transactions that are neither bank reconciliation nor adjustments. */
public record OtherCashMovement(UUID accountId, String currency, long otherMinor) {}
