package com.ledgerline.approvals.application;

import com.ledgerline.approvals.domain.AdjustmentProposal;
import com.ledgerline.approvals.domain.ApprovalAction;
import com.ledgerline.approvals.domain.ApprovalErrorCode;
import com.ledgerline.approvals.domain.ApprovalException;
import com.ledgerline.approvals.domain.ApprovalRequest;
import com.ledgerline.approvals.domain.ApprovalStatus;
import com.ledgerline.approvals.domain.ManualMatchProposal;
import com.ledgerline.approvals.persistence.ApprovalRepository;
import com.ledgerline.approvals.persistence.ApprovalRepository.NewRequest;
import com.ledgerline.ledger.application.DatabaseRejections;
import com.ledgerline.ledger.application.IdempotentOperation;
import com.ledgerline.ledger.application.IdempotentRequest;
import com.ledgerline.ledger.application.IdempotentSubmissions;
import com.ledgerline.ledger.application.OperationResult;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.application.StoredResponse;
import com.ledgerline.ledger.application.SubmissionOutcome;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.Direction;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionKind;
import com.ledgerline.reconciliation.application.BreakService;
import com.ledgerline.reconciliation.application.ManualMatchService;
import com.ledgerline.reconciliation.application.ManualMatchService.ManualMatch;
import com.ledgerline.reconciliation.application.ManualMatchService.Proposable;
import com.ledgerline.reconciliation.domain.MatchCandidate;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import java.util.function.Function;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.dao.DataAccessException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * Maker-checker approvals. A key with ledger:admin proposes an action; a different key with
 * ledger:approve approves or rejects it before it expires. Approving executes the action in the
 * approval's transaction: an ADJUSTMENT or WRITE_OFF posts its adjustment (a write-off also
 * resolves its break WRITTEN_OFF), a MANUAL_MATCH matches the break's line to the candidate and
 * posts bank cash as an automatic match would. The effect is attributed to the approving key, and
 * the request records both keys. If execution fails, nothing is recorded and the request stays
 * PROPOSED. Locks: the idempotency key, then the request row, then the break row, then the
 * reconciliation and posting locks of the action.
 */
@Service
public class ApprovalService {

  private static final String SEPARATION_CONSTRAINT = "approval_requests_separation";

  private final ApprovalRepository requests;
  private final ApprovalEvents events;
  private final ApprovalPayloads payloads;
  private final IdempotentSubmissions submissions;
  private final PostingService posting;
  private final BreakService breaks;
  private final ManualMatchService manualMatches;
  private final DatabaseRejections rejections;
  private final Clock clock;
  private final Duration ttl;
  private final MeterRegistry registry;

  ApprovalService(
      ApprovalRepository requests,
      ApprovalEvents events,
      ApprovalPayloads payloads,
      IdempotentSubmissions submissions,
      PostingService posting,
      BreakService breaks,
      ManualMatchService manualMatches,
      DatabaseRejections rejections,
      Clock clock,
      MeterRegistry registry,
      @Value("${ledgerline.approvals.time-to-live:PT72H}") Duration ttl) {
    if (ttl.isNegative() || ttl.isZero()) {
      throw new IllegalArgumentException("ledgerline.approvals.time-to-live must be positive");
    }
    this.requests = requests;
    this.events = events;
    this.payloads = payloads;
    this.submissions = submissions;
    this.posting = posting;
    this.breaks = breaks;
    this.manualMatches = manualMatches;
    this.rejections = rejections;
    this.clock = clock;
    this.ttl = ttl;
    this.registry = registry;
  }

  /** A proposal, validated by the API: the action and what it needs. */
  public record Proposal(
      ApprovalAction action,
      String reason,
      Optional<AdjustmentProposal> adjustment,
      Optional<UUID> breakId,
      Optional<UUID> candidateId) {}

  /**
   * Proposes an action, at most once for the key. The proposal is checked now against every rule
   * that does not depend on balances or periods; execution checks everything again.
   *
   * @throws ApprovalException INVALID_APPROVAL_REQUEST, or APPROVAL_REQUEST_EXISTS when a live
   *     request already names the break
   */
  public SubmissionOutcome propose(
      PrincipalId principal,
      IdempotencyKey key,
      byte[] fingerprint,
      UUID ledgerId,
      Proposal proposal,
      Function<ApprovalRequest, StoredResponse> renderer) {
    IdempotentRequest request =
        new IdempotentRequest(
            principal,
            key,
            LedgerId.of(ledgerId),
            IdempotentOperation.PROPOSE_APPROVAL,
            fingerprint);
    return submissions.submit(
        request,
        () -> {
          ApprovalRequest created = create(principal, ledgerId, proposal);
          return result(created, Optional.empty(), renderer);
        });
  }

  /**
   * Approves a proposed request and executes it, at most once for the key.
   *
   * @throws ApprovalException APPROVAL_REQUEST_NOT_FOUND, SELF_APPROVAL_FORBIDDEN,
   *     APPROVAL_REQUEST_DECIDED, APPROVAL_REQUEST_EXPIRED; or the error of the executed action
   */
  public SubmissionOutcome approve(
      PrincipalId principal,
      IdempotencyKey key,
      byte[] fingerprint,
      UUID requestId,
      String note,
      Function<ApprovalRequest, StoredResponse> renderer) {
    return decide(principal, key, fingerprint, requestId, note, true, renderer);
  }

  /** Rejects a proposed request, at most once for the key. */
  public SubmissionOutcome reject(
      PrincipalId principal,
      IdempotencyKey key,
      byte[] fingerprint,
      UUID requestId,
      String note,
      Function<ApprovalRequest, StoredResponse> renderer) {
    return decide(principal, key, fingerprint, requestId, note, false, renderer);
  }

  /** The adjustment an ADJUSTMENT or WRITE_OFF request posts. */
  public Optional<AdjustmentProposal> adjustmentOf(ApprovalRequest r) {
    return r.action() == ApprovalAction.MANUAL_MATCH
        ? Optional.empty()
        : Optional.of(payloads.adjustment(r.payloadJson()));
  }

  /** The candidate a MANUAL_MATCH request matches. */
  public Optional<ManualMatchProposal> manualMatchOf(ApprovalRequest r) {
    return r.action() == ApprovalAction.MANUAL_MATCH
        ? Optional.of(payloads.manualMatch(r.payloadJson()))
        : Optional.empty();
  }

  @Transactional(readOnly = true)
  public ApprovalRequest find(UUID requestId) {
    return requests.find(requestId).orElseThrow(() -> notFound(requestId));
  }

  @Transactional(readOnly = true)
  public List<ApprovalRequest> list(
      UUID ledgerId,
      Optional<ApprovalStatus> status,
      Optional<Instant> afterCreatedAt,
      Optional<UUID> afterId,
      int limit) {
    return requests.list(ledgerId, status, afterCreatedAt, afterId, limit);
  }

  /** Expires proposed requests past their expiry, in one transaction; returns how many. */
  @Transactional
  public int expireDue(int limit) {
    Instant now = now();
    List<ApprovalRequest> due = requests.lockExpired(now, limit);
    for (ApprovalRequest r : due) {
      requests.markExpired(r.id(), now);
      events.decided(requests.find(r.id()).orElseThrow(), ApprovalStatus.EXPIRED);
      count(r.action(), "expired");
    }
    return due.size();
  }

  private ApprovalRequest create(PrincipalId principal, UUID ledgerId, Proposal p) {
    requireReason(p.reason());
    Instant now = now();
    UUID id = UUID.randomUUID();
    String payload;
    Optional<String> ruleSetVersion = Optional.empty();
    switch (p.action()) {
      case ADJUSTMENT -> {
        if (p.breakId().isPresent() || p.candidateId().isPresent()) {
          throw invalid("an ADJUSTMENT request names no break or candidate");
        }
        AdjustmentProposal adjustment = requireAdjustment(p);
        posting.validateAdjustmentProposal(command(ledgerId, adjustment, p.reason()));
        payload = payloads.adjustment(adjustment, Optional.empty());
      }
      case WRITE_OFF -> {
        UUID breakId = p.breakId().orElseThrow(() -> invalid("a WRITE_OFF names its break"));
        if (p.candidateId().isPresent()) {
          throw invalid("a WRITE_OFF names no candidate");
        }
        AdjustmentProposal adjustment = requireAdjustment(p);
        breaks.requireWriteOffable(ledgerId, breakId);
        requireNoLiveRequest(breakId);
        posting.validateAdjustmentProposal(command(ledgerId, adjustment, p.reason()));
        payload = payloads.adjustment(adjustment, Optional.of(breakId));
      }
      case MANUAL_MATCH -> {
        UUID breakId = p.breakId().orElseThrow(() -> invalid("a MANUAL_MATCH names its break"));
        UUID candidateId =
            p.candidateId().orElseThrow(() -> invalid("a MANUAL_MATCH names its candidate"));
        if (p.adjustment().isPresent()) {
          throw invalid("a MANUAL_MATCH carries no adjustment");
        }
        Proposable proposable = manualMatches.requireProposable(ledgerId, breakId, candidateId);
        MatchCandidate candidate = proposable.candidate();
        requireNoLiveRequest(breakId);
        payload = payloads.manualMatch(breakId, candidate, proposable.currency());
        ruleSetVersion = Optional.of(candidate.ruleSetVersion());
      }
      default -> throw new IllegalStateException(p.action().name());
    }
    requests.insert(
        new NewRequest(
            id,
            ledgerId,
            p.action(),
            payload,
            p.reason().strip(),
            p.breakId(),
            p.candidateId(),
            ruleSetVersion,
            principal.value(),
            now.plus(ttl),
            now));
    ApprovalRequest created = requests.find(id).orElseThrow();
    events.requested(created);
    count(p.action(), "proposed");
    return created;
  }

  private SubmissionOutcome decide(
      PrincipalId principal,
      IdempotencyKey key,
      byte[] fingerprint,
      UUID requestId,
      String note,
      boolean approve,
      Function<ApprovalRequest, StoredResponse> renderer) {
    ApprovalRequest current = find(requestId);
    IdempotentRequest request =
        new IdempotentRequest(
            principal,
            key,
            LedgerId.of(current.ledgerId()),
            IdempotentOperation.DECIDE_APPROVAL,
            fingerprint);
    return submissions.submit(
        request,
        () -> {
          ApprovalRequest r = requests.lock(requestId).orElseThrow(() -> notFound(requestId));
          if (r.requestedBy().equals(principal.value())) {
            throw new ApprovalException(
                ApprovalErrorCode.SELF_APPROVAL_FORBIDDEN,
                "the key that proposed request " + requestId + " cannot decide it");
          }
          if (r.status() != ApprovalStatus.PROPOSED) {
            throw new ApprovalException(
                ApprovalErrorCode.APPROVAL_REQUEST_DECIDED,
                "request " + requestId + " is " + r.status());
          }
          Instant now = now();
          if (!now.isBefore(r.expiresAt())) {
            throw new ApprovalException(
                ApprovalErrorCode.APPROVAL_REQUEST_EXPIRED,
                "request " + requestId + " expired at " + r.expiresAt());
          }
          String decisionNote = note == null || note.isBlank() ? null : note.strip();
          if (decisionNote != null && decisionNote.length() > 500) {
            throw invalid("a decision note has at most 500 characters");
          }
          if (!approve) {
            markDecided(r, ApprovalStatus.REJECTED, principal, decisionNote, now);
            ApprovalRequest rejected = requests.find(r.id()).orElseThrow();
            events.decided(rejected, ApprovalStatus.REJECTED);
            count(r.action(), "rejected");
            return result(rejected, Optional.empty(), renderer);
          }
          markDecided(r, ApprovalStatus.APPROVED, principal, decisionNote, now);
          Effect effect = execute(r, principal);
          requests.markExecuted(r.id(), effect.transactionId(), effect.matchId(), now);
          ApprovalRequest executed = requests.find(r.id()).orElseThrow();
          events.decided(executed, ApprovalStatus.APPROVED);
          count(r.action(), "executed");
          return result(executed, Optional.of(TransactionId.of(effect.transactionId())), renderer);
        });
  }

  private record Effect(UUID transactionId, Optional<UUID> matchId) {}

  private Effect execute(ApprovalRequest r, PrincipalId approver) {
    return switch (r.action()) {
      case ADJUSTMENT -> {
        PostingResult posted =
            posting.postApprovedAdjustment(
                approver,
                command(r.ledgerId(), payloads.adjustment(r.payloadJson()), r.reason()),
                r.id());
        yield new Effect(posted.transactionId().value(), Optional.empty());
      }
      case WRITE_OFF -> {
        UUID breakId = r.breakId().orElseThrow();
        breaks.lockForWriteOff(r.ledgerId(), breakId);
        PostingResult posted =
            posting.postApprovedAdjustment(
                approver,
                command(r.ledgerId(), payloads.adjustment(r.payloadJson()), r.reason()),
                r.id());
        breaks.writeOffApproved(
            r.ledgerId(), breakId, posted.transactionId().value(), r.id(), r.reason(), approver);
        yield new Effect(posted.transactionId().value(), Optional.empty());
      }
      case MANUAL_MATCH -> {
        ManualMatch match =
            manualMatches.execute(
                r.ledgerId(),
                r.breakId().orElseThrow(),
                r.candidateId().orElseThrow(),
                r.id(),
                approver);
        yield new Effect(match.transactionId(), Optional.of(match.lineId()));
      }
    };
  }

  private static PostingCommand command(UUID ledgerId, AdjustmentProposal a, String reason) {
    List<EntryLine> lines =
        a.entries().stream()
            .map(e ->
                new EntryLine(
                    AccountId.of(e.accountId()),
                    Direction.valueOf(e.direction()),
                    Money.of(e.amountMinor(), CurrencyCode.of(e.currency()))))
            .toList();
    return new PostingCommand(
        LedgerId.of(ledgerId),
        a.description(),
        a.effectiveAt().orElse(null),
        lines,
        a.externalReference().orElse(null),
        null,
        TransactionKind.ADJUSTMENT,
        a.adjustsTransactionId().map(TransactionId::of).orElse(null),
        reason == null ? null : reason.strip());
  }

  private OperationResult result(
      ApprovalRequest r,
      Optional<TransactionId> transaction,
      Function<ApprovalRequest, StoredResponse> renderer) {
    return new OperationResult(
        OperationResult.ResourceType.APPROVAL_REQUEST,
        r.id(),
        transaction.orElse(null),
        renderer.apply(r).withLocation("/v1/approval-requests/" + r.id()));
  }

  private void requireNoLiveRequest(UUID breakId) {
    if (requests.liveRequestForBreak(breakId)) {
      throw new ApprovalException(
          ApprovalErrorCode.APPROVAL_REQUEST_EXISTS,
          "break " + breakId + " already has a proposed or executed approval request");
    }
  }

  private static AdjustmentProposal requireAdjustment(Proposal p) {
    return p.adjustment().orElseThrow(() -> invalid(p.action() + " needs an adjustment"));
  }

  private static void requireReason(String reason) {
    if (reason == null || reason.isBlank() || reason.strip().length() > 500) {
      throw invalid("a reason of 1 to 500 characters is required");
    }
  }

  private void count(ApprovalAction action, String outcome) {
    Counter.builder("ledger.approvals")
        .description("Approval requests proposed, executed, rejected and expired")
        .tag("action", action.name())
        .tag("outcome", outcome)
        .register(registry)
        .increment();
  }

  private static ApprovalException invalid(String message) {
    return new ApprovalException(ApprovalErrorCode.INVALID_APPROVAL_REQUEST, message);
  }

  private static ApprovalException notFound(UUID requestId) {
    return new ApprovalException(
        ApprovalErrorCode.APPROVAL_REQUEST_NOT_FOUND,
        "approval request " + requestId + " does not exist");
  }

  private Instant now() {
    return clock.instant().truncatedTo(ChronoUnit.MICROS);
  }

  /**
   * Records the decision. The database refuses a decision by the requesting key even if the check
   * above were bypassed; that backstop is counted and reported as the same error.
   */
  private void markDecided(
      ApprovalRequest r, ApprovalStatus status, PrincipalId principal, String note, Instant now) {
    try {
      requests.markDecided(r.id(), status, principal.value(), note, now);
    } catch (DataAccessException e) {
      if (rejections.isRejectionBy(e, SEPARATION_CONSTRAINT)) {
        rejections.recordBackstop(
            SEPARATION_CONSTRAINT, "23514", ApprovalErrorCode.SELF_APPROVAL_FORBIDDEN.name());
        throw new ApprovalException(
            ApprovalErrorCode.SELF_APPROVAL_FORBIDDEN,
            "the key that proposed request " + r.id() + " cannot decide it");
      }
      throw e;
    }
  }
}
