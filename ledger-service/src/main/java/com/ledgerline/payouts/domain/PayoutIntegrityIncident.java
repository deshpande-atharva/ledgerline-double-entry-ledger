package com.ledgerline.payouts.domain;

import java.time.Instant;
import java.util.Optional;
import java.util.UUID;

/**
 * A payout write the database rejected at commit as inconsistent after it passed the application's
 * checks. It stays open, and a CRITICAL review item, until a person resolves it.
 */
public record PayoutIntegrityIncident(
    UUID id,
    UUID ledgerId,
    Optional<UUID> payoutId,
    String operation,
    String sqlState,
    String detail,
    Instant occurredAt,
    Optional<Instant> resolvedAt,
    Optional<String> resolutionNote) {}
