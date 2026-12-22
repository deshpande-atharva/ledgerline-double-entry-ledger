package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import java.util.Objects;

/**
 * Who asks for an operation, under which key, on which ledger, and the fingerprint of the exact
 * request. The fingerprint covers method, path and body, so the same key cannot be reused for a
 * different operation or resource.
 */
public record IdempotentRequest(
    PrincipalId principal,
    IdempotencyKey key,
    LedgerId ledgerId,
    IdempotentOperation operation,
    byte[] fingerprint) {

  public IdempotentRequest {
    Objects.requireNonNull(principal, "principal");
    Objects.requireNonNull(key, "key");
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(operation, "operation");
    Objects.requireNonNull(fingerprint, "fingerprint");
    fingerprint = fingerprint.clone();
  }

  @Override
  public byte[] fingerprint() {
    return fingerprint.clone();
  }
}
