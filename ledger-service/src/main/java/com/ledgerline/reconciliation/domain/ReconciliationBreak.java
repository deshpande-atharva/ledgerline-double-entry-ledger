package com.ledgerline.reconciliation.domain;

import java.time.Instant;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.UUID;

/**
 * A recorded reconciliation break, with the version of the rule set that opened it. A resolved
 * break is final; a write-off or manual match names the approval request that made it.
 */
public record ReconciliationBreak(
    UUID id,
    UUID ledgerId,
    String currency,
    FileKind fileKind,
    BreakKind kind,
    Optional<UUID> fileId,
    Optional<UUID> lineId,
    SubjectType subjectType,
    Optional<UUID> subjectId,
    OptionalLong expectedMinor,
    OptionalLong actualMinor,
    Optional<String> detail,
    boolean open,
    Optional<Resolution> resolution,
    Optional<String> resolutionNote,
    Optional<UUID> adjustmentTransactionId,
    Instant openedAt,
    Optional<Instant> resolvedAt,
    Optional<UUID> resolvedBy,
    String ruleSetVersion,
    Optional<UUID> approvalRequestId) {}
