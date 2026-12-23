package com.ledgerline.payments.application;

import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.PrincipalId;
import java.util.Objects;

/**
 * Who asked for a payment operation and under which idempotency key, with the fingerprint of the
 * request that a replay must match.
 */
public record PaymentRequest(PrincipalId principal, IdempotencyKey key, byte[] fingerprint) {

  public PaymentRequest {
    Objects.requireNonNull(principal, "principal");
    Objects.requireNonNull(key, "key");
    Objects.requireNonNull(fingerprint, "fingerprint");
    if (fingerprint.length != 32) {
      throw new IllegalArgumentException("fingerprint must be a SHA-256 digest");
    }
    fingerprint = fingerprint.clone();
  }

  @Override
  public byte[] fingerprint() {
    return fingerprint.clone();
  }
}
