package com.ledgerline.ledger.domain;

/** A stored idempotency key that does not reference exactly one matching transaction. */
public record IdempotencyKeyIssue(PrincipalId apiKeyId, String idempotencyKey, String reason) {}
