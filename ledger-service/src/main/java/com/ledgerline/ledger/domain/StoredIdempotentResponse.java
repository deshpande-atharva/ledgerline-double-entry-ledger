package com.ledgerline.ledger.domain;

import java.util.Objects;
import java.util.Optional;
import java.util.UUID;

/**
 * The response recorded for a completed idempotency key: the resource it produced or changed, the
 * transaction it created if any, and the exact status, body and Location of the original response.
 */
public record StoredIdempotentResponse(
    Optional<TransactionId> transactionId,
    String resourceType,
    UUID resourceId,
    int status,
    String body,
    String location,
    byte[] requestFingerprint) {

  public StoredIdempotentResponse {
    Objects.requireNonNull(transactionId, "transactionId");
    Objects.requireNonNull(resourceType, "resourceType");
    Objects.requireNonNull(resourceId, "resourceId");
    Objects.requireNonNull(body, "body");
    Objects.requireNonNull(location, "location");
    Objects.requireNonNull(requestFingerprint, "requestFingerprint");
    requestFingerprint = requestFingerprint.clone();
  }

  @Override
  public byte[] requestFingerprint() {
    return requestFingerprint.clone();
  }
}
