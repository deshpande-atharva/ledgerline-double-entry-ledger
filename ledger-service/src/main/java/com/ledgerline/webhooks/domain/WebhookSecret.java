package com.ledgerline.webhooks.domain;

import java.time.Instant;
import java.util.Optional;
import java.util.UUID;

/**
 * A signing secret of an endpoint, as stored: AES-256-GCM ciphertext under the encryption key
 * {@code keyId}. Only ACTIVE secrets and RETIRING ones before their retirement time sign webhooks.
 */
public record WebhookSecret(
    UUID id,
    UUID endpointId,
    String keyId,
    byte[] nonce,
    byte[] ciphertext,
    SecretStatus status,
    Optional<Instant> retiresAt,
    Instant createdAt) {

  /** The status of a signing secret. */
  public enum SecretStatus {
    ACTIVE,
    RETIRING,
    RETIRED
  }

  public boolean signsAt(Instant now) {
    return status == SecretStatus.ACTIVE
        || (status == SecretStatus.RETIRING && retiresAt.map(now::isBefore).orElse(false));
  }
}
