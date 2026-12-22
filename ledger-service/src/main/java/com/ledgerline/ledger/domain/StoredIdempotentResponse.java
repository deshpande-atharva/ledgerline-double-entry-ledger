package com.ledgerline.ledger.domain;

import java.util.Objects;

/** The response recorded for a completed idempotency key: status code and exact body. */
public record StoredIdempotentResponse(
    TransactionId transactionId, int status, String body, byte[] requestFingerprint) {

  public StoredIdempotentResponse {
    Objects.requireNonNull(transactionId, "transactionId");
    Objects.requireNonNull(body, "body");
    Objects.requireNonNull(requestFingerprint, "requestFingerprint");
    requestFingerprint = requestFingerprint.clone();
  }

  @Override
  public byte[] requestFingerprint() {
    return requestFingerprint.clone();
  }
}
