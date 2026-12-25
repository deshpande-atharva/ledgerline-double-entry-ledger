package com.ledgerline.webhooks.domain;

import java.time.Instant;
import java.util.List;
import java.util.Optional;
import java.util.UUID;

/** One HTTP attempt of a delivery, with the secrets it was signed with and its outcome. */
public record DeliveryAttempt(
    UUID id,
    UUID deliveryId,
    int attemptNo,
    UUID leaseId,
    List<UUID> signedWith,
    Instant startedAt,
    Optional<Instant> finishedAt,
    Optional<Integer> httpStatus,
    Optional<Integer> latencyMs,
    Optional<String> errorClass,
    Optional<String> responseExcerpt) {

  public DeliveryAttempt {
    signedWith = List.copyOf(signedWith);
  }
}
