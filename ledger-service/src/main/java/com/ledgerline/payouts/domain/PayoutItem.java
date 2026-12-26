package com.ledgerline.payouts.domain;

import java.util.UUID;

/** A source transaction paid by a payout; inactive once the payout is canceled or returned. */
public record PayoutItem(
    UUID id,
    UUID payoutId,
    UUID sourceTransactionId,
    Movement movement,
    long merchantAmountMinor,
    boolean active) {}
