package com.ledgerline.approvals.domain;

import java.util.List;
import java.util.UUID;

/**
 * The candidate a MANUAL_MATCH request matches, as it was stored with the break when proposed: its
 * rank, matching pass, subjects, amount in minor units and currency, and its score as JSON.
 */
public record ManualMatchProposal(
    UUID candidateId,
    int rank,
    String pass,
    String subjectType,
    List<UUID> subjectIds,
    long amountMinor,
    String currency,
    String scoreJson) {

  public ManualMatchProposal {
    subjectIds = List.copyOf(subjectIds);
  }
}
