package com.ledgerline.approvals.application;

import com.ledgerline.approvals.domain.ApprovalRequest;
import com.ledgerline.approvals.domain.ApprovalStatus;
import com.ledgerline.approvals.persistence.ApprovalRepository;
import com.ledgerline.events.v1.ApprovalDecided;
import com.ledgerline.events.v1.ApprovalRequested;
import com.ledgerline.outbox.AggregateType;
import com.ledgerline.outbox.OutboxWriter;
import java.time.Instant;
import java.util.UUID;
import org.springframework.stereotype.Component;

/**
 * Records each proposal and decision as an approval event and writes its outbox event, in the
 * transaction that makes it. The request row is new or locked in that transaction, so aggregate
 * versions are allocated in order.
 */
@Component
class ApprovalEvents {

  private final ApprovalRepository requests;
  private final OutboxWriter outbox;

  ApprovalEvents(ApprovalRepository requests, OutboxWriter outbox) {
    this.requests = requests;
    this.outbox = outbox;
  }

  void requested(ApprovalRequest r) {
    UUID source =
        requests.insertEvent(
            r.ledgerId(), r.id(), "APPROVAL_REQUESTED", ApprovalStatus.PROPOSED, r.createdAt());
    outbox.append(
        AggregateType.APPROVAL_REQUEST,
        ApprovalRequested.class,
        r.id(),
        source,
        r.ledgerId(),
        r.createdAt(),
        envelope ->
            ApprovalRequested.newBuilder()
                .setEnvelope(envelope)
                .setApprovalRequestId(r.id().toString())
                .setLedgerId(r.ledgerId().toString())
                .setAction(r.action().name())
                .setBreakId(r.breakId().map(UUID::toString).orElse(null))
                .setCandidateId(r.candidateId().map(UUID::toString).orElse(null))
                .setReason(r.reason())
                .setRequestedBy(r.requestedBy().toString())
                .setExpiresAt(r.expiresAt())
                .setRequestedAt(r.createdAt())
                .setRuleSetVersion(r.ruleSetVersion().orElse(null))
                .build());
  }

  /**
   * Publishes a decision. An approval is published as APPROVED with the effect it executed in the
   * same transaction.
   */
  void decided(ApprovalRequest r, ApprovalStatus status) {
    Instant at = r.decidedAt().orElseThrow();
    UUID source = requests.insertEvent(r.ledgerId(), r.id(), "APPROVAL_DECIDED", status, at);
    outbox.append(
        AggregateType.APPROVAL_REQUEST,
        ApprovalDecided.class,
        r.id(),
        source,
        r.ledgerId(),
        at,
        envelope ->
            ApprovalDecided.newBuilder()
                .setEnvelope(envelope)
                .setApprovalRequestId(r.id().toString())
                .setLedgerId(r.ledgerId().toString())
                .setAction(r.action().name())
                .setStatus(status.name())
                .setRequestedBy(r.requestedBy().toString())
                .setDecidedBy(r.decidedBy().map(UUID::toString).orElse(null))
                .setDecisionNote(r.decisionNote().orElse(null))
                .setExecutedTransactionId(
                    r.executedTransactionId().map(UUID::toString).orElse(null))
                .setExecutedMatchId(r.executedMatchId().map(UUID::toString).orElse(null))
                .setDecidedAt(at)
                .build());
  }
}
