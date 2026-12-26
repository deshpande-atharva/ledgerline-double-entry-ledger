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
      throw new IllegalArgumentException(resolution + " is an operator's resolution");
    }
    return resolveLocked(
        breaks.lock(breakId).orElseThrow(), resolution, note, Optional.empty(), principal);
  }

  /**
   * Resolves an open break as an operator. WRITTEN_OFF applies to bank statement breaks and names
   * the posted ADJUSTMENT of bank cash that corrects the ledger; the database checks the link
   * before this returns. Resolving a break again with the same resolution returns it unchanged.
   *
   * @throws ReconciliationException BREAK_NOT_FOUND; BREAK_ALREADY_RESOLVED when it was resolved
   *     differently; INVALID_BREAK_RESOLUTION for an automatic resolution, a missing note, or a
   *     write-off without a valid adjustment
   */
  @Transactional
  public ReconciliationBreak resolve(
      UUID ledgerId,
      UUID breakId,
      Resolution resolution,
      String note,
      Optional<UUID> adjustmentTransactionId,
      PrincipalId principal) {
    ReconciliationBreak b =
        breaks
            .lock(breakId)
            .filter(x -> x.ledgerId().equals(ledgerId))
            .orElseThrow(() ->
                new ReconciliationException(
                    ReconciliationErrorCode.BREAK_NOT_FOUND,
                    "break " + breakId + " does not exist"));
    if (!b.open()) {
      if (b.resolution().orElseThrow() == resolution
          && b.adjustmentTransactionId().equals(adjustmentTransactionId)) {
        return b;
      }
      throw new ReconciliationException(
          ReconciliationErrorCode.BREAK_ALREADY_RESOLVED,
          "break %s was resolved %s".formatted(breakId, b.resolution().orElseThrow()));
    }
    if (!resolution.manual()) {
      throw invalid(resolution + " is recorded by reconciliation, not by an operator");
    }
    if (note == null || note.isBlank() || note.length() > 500) {
      throw invalid("a resolution note of 1 to 500 characters is required");
    }
    if (resolution == Resolution.WRITTEN_OFF) {
      if (b.fileKind() != FileKind.BANK_STATEMENT) {
        throw invalid("only a bank statement break is written off; others do not move cash");
      }
      if (adjustmentTransactionId.isEmpty()) {
        throw invalid("a write-off names the ADJUSTMENT transaction that corrects bank cash");
      }
    } else if (adjustmentTransactionId.isPresent()) {
      throw invalid("only a write-off names an adjustment transaction");
    }
    try {
      ReconciliationBreak resolved =
          resolveLocked(b, resolution, note.strip(), adjustmentTransactionId, principal);
      jdbc.sql("SET CONSTRAINTS ledger.reconciliation_breaks_write_off_checked IMMEDIATE").update();
      return resolved;
    } catch (DataAccessException e) {
      String state = sqlState(e);
      if ("LL160".equals(state) || "23505".equals(state)) {
        throw invalid(
            "transaction %s is not an unlinked posted adjustment of bank cash in %s"
                .formatted(adjustmentTransactionId.orElseThrow(), b.currency()));
      }
      throw e;
    }
  }

  private ReconciliationBreak resolveLocked(
      ReconciliationBreak b,
      Resolution resolution,
      String note,
      Optional<UUID> adjustment,
      PrincipalId principal) {
    breaks.resolve(b.id(), resolution, note, adjustment, principal.value(), now());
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
