package com.ledgerline.approvals.domain;

import java.time.Instant;
import java.util.Optional;
import java.util.UUID;

/**
 * A recorded approval request. The payload is the validated action in its stored JSON form: the
 * adjustment of an ADJUSTMENT or WRITE_OFF request, the candidate of a MANUAL_MATCH request.
 */
public record ApprovalRequest(
    UUID id,
    UUID ledgerId,
    ApprovalAction action,
    String payloadJson,
    String reason,
    Optional<UUID> breakId,
    Optional<UUID> candidateId,
    Optional<String> ruleSetVersion,
    UUID requestedBy,
    ApprovalStatus status,
    Instant expiresAt,
    Optional<UUID> decidedBy,
    Optional<Instant> decidedAt,
    Optional<String> decisionNote,
    Optional<UUID> executedTransactionId,
    Optional<UUID> executedMatchId,
    Optional<Instant> executedAt,
    Instant createdAt) {}
