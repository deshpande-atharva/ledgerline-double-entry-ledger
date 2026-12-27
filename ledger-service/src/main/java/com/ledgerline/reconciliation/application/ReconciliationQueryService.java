package com.ledgerline.reconciliation.application;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.reconciliation.domain.BreakFilter;
import com.ledgerline.reconciliation.domain.FileKind;
import com.ledgerline.reconciliation.domain.FileStatus;
import com.ledgerline.reconciliation.domain.InboundFile;
import com.ledgerline.reconciliation.domain.MatchCandidate;
import com.ledgerline.reconciliation.domain.OtherCashMovement;
import com.ledgerline.reconciliation.domain.ReconciliationBreak;
import com.ledgerline.reconciliation.domain.ReconciliationErrorCode;
import com.ledgerline.reconciliation.domain.ReconciliationException;
import com.ledgerline.reconciliation.persistence.BreakRepository;
import com.ledgerline.reconciliation.persistence.InboundFileRepository;
import com.ledgerline.reconciliation.persistence.MatchCandidateRepository;
import com.ledgerline.reconciliation.persistence.ReconciliationConsistencyQueries;
import com.ledgerline.reconciliation.persistence.ReconciliationRecordRepository;
import com.ledgerline.reconciliation.persistence.ReferenceRepository;
import java.time.Clock;
import java.time.Instant;
import java.time.LocalDate;
import java.time.temporal.ChronoUnit;
import java.util.List;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.UUID;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/** Reads of inbound files, breaks and daily summaries, and the per-ledger settings. */
@Service
public class ReconciliationQueryService {

  private final InboundFileRepository files;
  private final BreakRepository breaks;
  private final ReferenceRepository references;
  private final ReconciliationConsistencyQueries queries;
  private final ReconciliationRecordRepository records;
  private final MatchCandidateRepository candidates;
  private final Clock clock;

  ReconciliationQueryService(
      InboundFileRepository files,
      BreakRepository breaks,
      ReferenceRepository references,
      ReconciliationConsistencyQueries queries,
      ReconciliationRecordRepository records,
      MatchCandidateRepository candidates,
      Clock clock) {
    this.candidates = candidates;
    this.files = files;
    this.breaks = breaks;
    this.references = references;
    this.queries = queries;
    this.records = records;
    this.clock = clock;
  }

  /** A day of reconciliation in one ledger and currency. */
  public record DailySummary(
      LedgerId ledgerId,
      String currency,
      LocalDate day,
      List<FileCount> files,
      List<BreakCount> breaks,
      OptionalLong bankCashMinor,
      long unrecognizedStatementMinor,
      long otherCashMovementsMinor) {}

  /** Files of a day in one kind and status. */
  public record FileCount(String kind, String status, long count) {}

  /** Breaks of one kind opened and resolved on a day, and still open. */
  public record BreakCount(String fileKind, String kind, long opened, long resolved, long open) {}

  @Transactional(readOnly = true)
  public List<InboundFile> files(
      LedgerId ledgerId,
      Optional<FileKind> kind,
      Optional<FileStatus> status,
      Optional<Instant> afterReceivedAt,
      Optional<UUID> afterId,
      int limit) {
    return files.list(ledgerId.value(), kind, status, afterReceivedAt, afterId, limit);
  }

  @Transactional(readOnly = true)
  public List<ReconciliationBreak> breaks(
      LedgerId ledgerId,
      BreakFilter filter,
      Optional<Instant> afterOpenedAt,
      Optional<UUID> afterId,
      int limit) {
    return breaks.list(ledgerId.value(), filter, afterOpenedAt, afterId, limit);
  }

  @Transactional(readOnly = true)
  public ReconciliationBreak breakOf(LedgerId ledgerId, UUID breakId) {
    return breaks
        .find(breakId)
        .filter(b -> b.ledgerId().equals(ledgerId.value()))
        .orElseThrow(() ->
            new ReconciliationException(
                ReconciliationErrorCode.BREAK_NOT_FOUND, "break " + breakId + " does not exist"));
  }

  /** A break, found by id alone; the caller checks access to its ledger. */
  @Transactional(readOnly = true)
  public ReconciliationBreak breakById(UUID breakId) {
    return breaks
        .find(breakId)
        .orElseThrow(() ->
            new ReconciliationException(
                ReconciliationErrorCode.BREAK_NOT_FOUND, "break " + breakId + " does not exist"));
  }

  /** The stored candidates of a break, best first; empty for a break that is not ambiguous. */
  @Transactional(readOnly = true)
  public List<MatchCandidate> candidates(UUID breakId) {
    return candidates.ofBreak(breakId);
  }

  @Transactional(readOnly = true)
  public DailySummary summary(LedgerId ledgerId, String currency, LocalDate day) {
    long other =
        queries.otherCashMovements(ledgerId.value()).stream()
            .filter(o -> o.currency().equals(currency))
            .mapToLong(OtherCashMovement::otherMinor)
            .sum();
    return new DailySummary(
        ledgerId,
        currency,
        day,
        files.countsOfDay(ledgerId.value(), currency, day).stream()
            .map(f -> new FileCount(f.kind(), f.status(), f.count()))
            .toList(),
        breaks.day(ledgerId.value(), currency, day).stream()
            .map(b -> new BreakCount(b.fileKind(), b.kind(), b.opened(), b.resolved(), b.open()))
            .toList(),
        references.bankCash(ledgerId.value(), currency),
        breaks.openStatementLineAmount(ledgerId.value(), currency),
        other);
  }

  @Transactional(readOnly = true)
  public boolean requireReconciledSettlement(LedgerId ledgerId) {
    return records.requireReconciledSettlement(ledgerId.value());
  }

  /**
   * Sets whether card items of the ledger become payable only once their settlement batch's bank
   * deposit is matched.
   */
  @Transactional
  public boolean setRequireReconciledSettlement(
      LedgerId ledgerId, boolean require, PrincipalId principal) {
    records.upsertSettings(
        ledgerId.value(),
        require,
        principal.value(),
        clock.instant().truncatedTo(ChronoUnit.MICROS));
    return require;
  }
}
