package com.ledgerline.ledger.domain;

/** Posted, pending and available balances in minor units, positive on the normal side. */
public record Balances(long posted, long pending, long available) {}
