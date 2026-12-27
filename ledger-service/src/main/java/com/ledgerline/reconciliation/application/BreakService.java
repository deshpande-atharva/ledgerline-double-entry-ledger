package com.ledgerline.reconciliation.application;

import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.reconciliation.domain.FileKind;
import com.ledgerline.reconciliation.domain.ReconciliationBreak;
import com.ledgerline.reconciliation.domain.ReconciliationErrorCode;
import com.ledgerline.reconciliation.domain.ReconciliationException;
import com.ledgerline.reconciliation.domain.Resolution;
import com.ledgerline.reconciliation.persistence.BreakRepository;
import com.ledgerline.reconciliation.persistence.BreakRepository.NewBreak;
import java.sql.SQLException;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.Optional;
import java.util.UUID;
import org.springframework.dao.DataAccessException;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Opens and resolves reconciliation breaks. Opening is idempotent by the break's dedupe key, so a
 * reconciliation that runs again never opens a break twice. A resolved break is final.
 */
@Service
public class BreakService {

  private final BreakRepository breaks;
  private final ReconciliationEvents events;
  private final ReconciliationMetrics metrics;
  private final JdbcClient jdbc;
  private final Clock clock;

  BreakService(
      BreakRepository breaks,
      ReconciliationEvents events,
      ReconciliationMetrics metrics,
      JdbcClient jdbc,
      Clock clock) {
    this.breaks = breaks;
    this.events = events;
    this.metrics = metrics;
    this.jdbc = jdbc;
    this.clock = clock;
  }

  /** Opens a break, in the caller's transaction; empty when its dedupe key is already open. */
  @Transactional(propagation = Propagation.MANDATORY)
  public Optional<ReconciliationBreak> open(NewBreak b) {
    Optional<UUID> id = breaks.insert(UUID.randomUUID(), b, now());
    if (id.isEmpty()) {
      return Optional.empty();
    }
    ReconciliationBreak opened = breaks.find(id.get()).orElseThrow();
    events.breakOpened(opened);
    metrics.breakOpened(opened.kind().name());
    return Optional.of(opened);
  }

  /**
   * Resolves an open break automatically (AUTO_TIMING or MATCHED_LATER), in the caller's
   * transaction.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public ReconciliationBreak resolveAutomatically(
      UUID breakId, Resolution resolution, String note, PrincipalId principal) {
    if (resolution.manual()) {
      throw new IllegalArgumentException(resolution + " is not an automatic resolution");
    }
    return resolveLocked(
        breaks.lock(breakId).orElseThrow(),
        resolution,
        note,
        Optional.empty(),
        Optional.empty(),
        principal);
  }

  /**
   * Resolves an open break as an operator: EXTERNAL_FIX or FALSE_POSITIVE, which move no money.
   * WRITTEN_OFF and MATCHED_MANUALLY are recorded only by executing an approved approval request.
   * Resolving a break again with the same resolution returns it unchanged.
   *
   * @throws ReconciliationException BREAK_NOT_FOUND; BREAK_ALREADY_RESOLVED when it was resolved
   *     differently; RESOLUTION_REQUIRES_APPROVAL for a write-off or manual match;
   *     INVALID_BREAK_RESOLUTION for an automatic resolution, a missing note, or an adjustment
   */
  @Transactional
  public ReconciliationBreak resolve(
      UUID ledgerId,
      UUID breakId,
      Resolution resolution,
      String note,
      Optional<UUID> adjustmentTransactionId,
      PrincipalId principal) {
    ReconciliationBreak b = lockInLedger(ledgerId, breakId);
    if (!b.open()) {
      if (b.resolution().orElseThrow() == resolution
          && b.adjustmentTransactionId().equals(adjustmentTransactionId)) {
        return b;
      }
      throw alreadyResolved(b);
    }
    if (resolution.approvalRequired()) {
      throw new ReconciliationException(
          ReconciliationErrorCode.RESOLUTION_REQUIRES_APPROVAL,
          resolution
              + " is recorded by an approved approval request; propose one through the"
              + " approvals API");
    }
    if (!resolution.manual()) {
      throw invalid(resolution + " is recorded by reconciliation, not by an operator");
    }
    requireNote(note);
    if (adjustmentTransactionId.isPresent()) {
      throw invalid("only a write-off names an adjustment transaction");
    }
    return resolveLocked(
        b, resolution, note.strip(), Optional.empty(), Optional.empty(), principal);
  }

  /**
   * Checks that an open break can be written off: a bank statement break in the ledger. For a
   * proposal; the write-off itself is {@link #writeOffApproved}.
   */
  @Transactional(readOnly = true)
  public ReconciliationBreak requireWriteOffable(UUID ledgerId, UUID breakId) {
    ReconciliationBreak b = findInLedger(ledgerId, breakId);
    if (!b.open()) {
      throw alreadyResolved(b);
    }
    if (b.fileKind() != FileKind.BANK_STATEMENT) {
      throw invalid("only a bank statement break is written off; others do not move cash");
    }
    return b;
  }

  /**
   * Locks an open bank statement break for a write-off, in the approval's transaction, before the
   * adjustment is posted, so the break row is locked ahead of every posting lock.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public ReconciliationBreak lockForWriteOff(UUID ledgerId, UUID breakId) {
    ReconciliationBreak b = lockInLedger(ledgerId, breakId);
    if (!b.open()) {
      throw alreadyResolved(b);
    }
    if (b.fileKind() != FileKind.BANK_STATEMENT) {
      throw invalid("only a bank statement break is written off; others do not move cash");
    }
    return b;
  }

  /**
   * Writes off an open bank statement break as the effect of the approval request {@code
   * approvalId}, linking the ADJUSTMENT of bank cash it posted. Runs in the approval's transaction,
   * after the approval row; the database checks the adjustment and the approval at commit.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public ReconciliationBreak writeOffApproved(
      UUID ledgerId,
      UUID breakId,
      UUID adjustmentTransactionId,
      UUID approvalId,
      String note,
      PrincipalId principal) {
    ReconciliationBreak b = lockInLedger(ledgerId, breakId);
    if (!b.open()) {
      throw alreadyResolved(b);
    }
    if (b.fileKind() != FileKind.BANK_STATEMENT) {
      throw invalid("only a bank statement break is written off; others do not move cash");
    }
    requireNote(note);
    try {
      ReconciliationBreak resolved =
          resolveLocked(
              b,
              Resolution.WRITTEN_OFF,
              note.strip(),
              Optional.of(adjustmentTransactionId),
              Optional.of(approvalId),
              principal);
      jdbc.sql("SET CONSTRAINTS ledger.reconciliation_breaks_write_off_checked IMMEDIATE").update();
      return resolved;
    } catch (DataAccessException e) {
      String state = sqlState(e);
      if ("LL160".equals(state) || "23505".equals(state)) {
        throw invalid(
            "transaction %s is not an unlinked posted adjustment of bank cash in %s"
                .formatted(adjustmentTransactionId, b.currency()));
      }
      throw e;
    }
  }

  /**
   * Resolves an AMBIGUOUS_MATCH break MATCHED_MANUALLY, in the caller's transaction, after its line
   * has been matched as the effect of {@code approvalId}.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  ReconciliationBreak matchedManually(
      ReconciliationBreak locked, UUID approvalId, String note, PrincipalId principal) {
    return resolveLocked(
        locked,
        Resolution.MATCHED_MANUALLY,
        note,
        Optional.empty(),
        Optional.of(approvalId),
        principal);
  }

  /** The break, locked, if it belongs to the ledger. */
  ReconciliationBreak lockInLedger(UUID ledgerId, UUID breakId) {
    return breaks
        .lock(breakId)
        .filter(x -> x.ledgerId().equals(ledgerId))
        .orElseThrow(() -> notFound(breakId));
  }

  private ReconciliationBreak findInLedger(UUID ledgerId, UUID breakId) {
    return breaks
        .find(breakId)
        .filter(x -> x.ledgerId().equals(ledgerId))
        .orElseThrow(() -> notFound(breakId));
  }

  private static ReconciliationException notFound(UUID breakId) {
    return new ReconciliationException(
        ReconciliationErrorCode.BREAK_NOT_FOUND, "break " + breakId + " does not exist");
  }

  static ReconciliationException alreadyResolved(ReconciliationBreak b) {
    return new ReconciliationException(
        ReconciliationErrorCode.BREAK_ALREADY_RESOLVED,
        "break %s was resolved %s".formatted(b.id(), b.resolution().orElseThrow()));
  }

  private static void requireNote(String note) {
    if (note == null || note.isBlank() || note.length() > 500) {
      throw invalid("a resolution note of 1 to 500 characters is required");
    }
  }

  private ReconciliationBreak resolveLocked(
      ReconciliationBreak b,
      Resolution resolution,
      String note,
      Optional<UUID> adjustment,
      Optional<UUID> approval,
      PrincipalId principal) {
    breaks.resolve(b.id(), resolution, note, adjustment, approval, principal.value(), now());
    ReconciliationBreak resolved = breaks.find(b.id()).orElseThrow();
    events.breakResolved(resolved);
    metrics.breakResolved(resolved.kind().name(), resolution.name());
    return resolved;
  }

  private static ReconciliationException invalid(String message) {
    return new ReconciliationException(ReconciliationErrorCode.INVALID_BREAK_RESOLUTION, message);
  }

  private static String sqlState(Throwable e) {
    for (Throwable t = e; t != null; t = t.getCause()) {
      if (t instanceof SQLException s && s.getSQLState() != null) {
        return s.getSQLState();
      }
    }
    return null;
  }

  private Instant now() {
    return clock.instant().truncatedTo(ChronoUnit.MICROS);
  }
}
