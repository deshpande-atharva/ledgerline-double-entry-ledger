package com.ledgerline.reconciliation.domain;

import java.time.Instant;
import java.util.List;
import java.util.UUID;

/**
 * A stored candidate of an AMBIGUOUS_MATCH break: the subjects its line may stand for, ranked, with
 * the structured score that ranked it.
 */
public record MatchCandidate(
    UUID id,
    UUID breakId,
    int rank,
    CandidateMatching.Pass pass,
    SubjectType subjectType,
    List<UUID> subjectIds,
    long amountMinor,
    String scoreJson,
    String ruleSetVersion,
    Instant createdAt) {}
