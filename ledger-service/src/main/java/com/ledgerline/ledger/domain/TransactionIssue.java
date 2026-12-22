package com.ledgerline.ledger.domain;

/** A stored transaction that violates the balancing rules. */
public record TransactionIssue(TransactionId transactionId, String reason) {}
