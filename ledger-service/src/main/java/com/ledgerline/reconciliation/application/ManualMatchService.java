package com.ledgerline.reconciliation.application;

import com.ledgerline.ledger.application.BankPostings;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.reconciliation.domain.BreakKind;
import com.ledgerline.reconciliation.domain.FileKind;
import com.ledgerline.reconciliation.domain.InboundFile;
import com.ledgerline.reconciliation.domain.MatchCandidate;
import com.ledgerline.reconciliation.domain.ReconciliationBreak;
import com.ledgerline.reconciliation.domain.ReconciliationErrorCode;
import com.ledgerline.reconciliation.domain.ReconciliationException;
import com.ledgerline.reconciliation.domain.Resolution;
import com.ledgerline.reconciliation.domain.StatementLineClass;
import com.ledgerline.reconciliation.domain.SubjectType;
import com.ledgerline.reconciliation.persistence.BreakRepository;
import com.ledgerline.reconciliation.persistence.ExpectationRepository;
import com.ledgerline.reconciliation.persistence.ExpectationRepository.Type;
import com.ledgerline.reconciliation.persistence.InboundFileRepository;
import com.ledgerline.reconciliation.persistence.MatchCandidateRepository;
import com.ledgerline.reconciliation.persistence.ReferenceRepository;
import com.ledgerline.reconciliation.persistence.StagedLineRepository;
import com.ledgerline.reconciliation.persistence.StagedLineRepository.StoredStatementLine;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.SQLException;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.dao.DataAccessException;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Manual matching of the statement line of an AMBIGUOUS_MATCH break to one of its stored
 * candidates: one settlement batch or payout, or a set of up to the matching's maximum number of
 * subjects of one kind whose amounts sum exactly to the line. Bank cash is posted once, for the
 * line; every subject is recorded against the line, at most once across all lines, and has its
 * pending expectation and any missing break cleared as an automatic match would. The database
 * applies the same checks as to an automatic match, and the match is the effect of an executed
 * approval request.
 */
@Service
public class ManualMatchService {

  private final BreakService breaks;
  private final BreakRepository breakRecords;
  private final MatchCandidateRepository candidates;
  private final StagedLineRepository lines;
  private final InboundFileRepository files;
  private final ReferenceRepository references;
  private final ExpectationRepository expectations;
  private final BankPostings postings;
  private final ReconciliationMetrics metrics;
  private final JdbcClient jdbc;
  private final Clock clock;
  private final int maxSubjects;

  ManualMatchService(
      BreakService breaks,
      BreakRepository breakRecords,
      MatchCandidateRepository candidates,
      StagedLineRepository lines,
      InboundFileRepository files,
      ReferenceRepository references,
      ExpectationRepository expectations,
      BankPostings postings,
      ReconciliationMetrics metrics,
      JdbcClient jdbc,
      Clock clock,
      ReconciliationProperties properties) {
    this.breaks = breaks;
    this.breakRecords = breakRecords;
    this.candidates = candidates;
    this.lines = lines;
    this.files = files;
    this.references = references;
    this.expectations = expectations;
    this.postings = postings;
    this.metrics = metrics;
    this.jdbc = jdbc;
    this.clock = clock;
    this.maxSubjects = properties.matching().maxSubjects();
  }

  /** What a manual match did: the line it matched and the bank cash transaction it posted. */
  public record ManualMatch(UUID lineId, UUID transactionId, ReconciliationBreak resolved) {}

  /** A candidate that may be proposed, with the currency of its break. */
  public record Proposable(MatchCandidate candidate, String currency) {}

  /**
   * Checks that a candidate can be proposed for a manual match: the break is an open
   * AMBIGUOUS_MATCH break of a bank statement in the ledger and the candidate is one of its
   * candidates of at most the maximum number of settlement batches or payouts.
   */
  @Transactional(readOnly = true)
  public Proposable requireProposable(UUID ledgerId, UUID breakId, UUID candidateId) {
    ReconciliationBreak b =
        breakRecords
            .find(breakId)
            .filter(x -> x.ledgerId().equals(ledgerId))
            .orElseThrow(() ->
                new ReconciliationException(
                    ReconciliationErrorCode.BREAK_NOT_FOUND,
                    "break " + breakId + " does not exist"));
    return new Proposable(requireMatchable(b, candidateId), b.currency());
  }

  /**
   * Matches the line of the break to the candidate's subjects, as the effect of the approval
   * request {@code approvalId}, in the approval's transaction (after the approval row, before any
   * reconciliation or posting lock). Clears each subject's pending expectation and resolves a
   * missing break about it as MATCHED_LATER, as an automatic match would. Subjects are recorded in
   * ascending id order, so concurrent matches of overlapping sets wait rather than deadlock.
   *
   * @throws ReconciliationException BREAK_NOT_FOUND, BREAK_ALREADY_RESOLVED, CANDIDATE_NOT_FOUND,
   *     or MANUAL_MATCH_NOT_POSSIBLE when the subject was matched or changed since it was proposed
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public ManualMatch execute(
      UUID ledgerId, UUID breakId, UUID candidateId, UUID approvalId, PrincipalId principal) {
    ReconciliationBreak b = breaks.lockInLedger(ledgerId, breakId);
    MatchCandidate candidate = requireMatchable(b, candidateId);
    StoredStatementLine stored = lines.statementLine(b.lineId().orElseThrow()).orElseThrow();
    if (!stored.classification().map("AMBIGUOUS_MATCH"::equals).orElse(false)) {
      throw notPossible("statement line " + stored.id() + " is no longer ambiguous");
    }
    InboundFile file = files.find(stored.fileId()).orElseThrow();
    if (candidate.amountMinor() != stored.line().amountMinor()) {
      throw notPossible("the candidate's amount differs from the line's");
    }
    List<UUID> subjects = candidate.subjectIds().stream().sorted().toList();
    boolean deposit = candidate.subjectType() == SubjectType.SETTLEMENT_BATCH;
    for (UUID subject : subjects) {
      if (deposit ? lines.batchDeposited(subject) : lines.payoutCleared(subject)) {
        throw notPossible("subject " + subject + " has been matched to another line");
      }
    }
    LedgerId ledger = LedgerId.of(ledgerId);
    CurrencyCode currency = CurrencyCode.of(b.currency());
    String description =
        "Bank line " + stored.line().bankReference() + " of " + stored.line().valueDate();
    String reference = "bank-line:" + stored.id();
    String subjectList =
        subjects.size() == 1 ? subjects.getFirst().toString() : subjects.toString();
    try {
      TransactionId posted =
          deposit
              ? postings.postDeposit(
                  principal, ledger, currency, stored.line().amountMinor(), description, reference)
              : postings.postPayoutCleared(
                  principal, ledger, currency, stored.line().amountMinor(), description, reference);
      boolean late = false;
      for (UUID subject : subjects) {
        if (deposit) {
          boolean pending = expectations.clear(Type.BATCH_DEPOSIT, subject, now());
          late |=
              pending
                  || references
                      .batch(subject)
                      .map(x -> stored.line().valueDate().isAfter(x.settlementDate()))
                      .orElse(false);
        } else {
          expectations.clear(Type.PAYOUT_DEBIT, subject, now());
        }
      }
      boolean single = subjects.size() == 1;
      if (!single) {
        for (UUID subject : subjects) {
          lines.recordLineSubject(
              stored.id(),
              candidate.subjectType().name(),
              subject,
              deposit
                  ? references.batch(subject).orElseThrow(() -> gone(subject)).netMinor()
                  : -references.payout(subject).orElseThrow(() -> gone(subject)).amountMinor());
        }
      }
      lines.matchStatementLineManually(
          stored.id(),
          deposit ? StatementLineClass.DEPOSIT_MATCHED : StatementLineClass.PAYOUT_MATCHED,
          deposit && single ? Optional.of(subjects.getFirst()) : Optional.empty(),
          !deposit && single ? Optional.of(subjects.getFirst()) : Optional.empty(),
          posted.value(),
          late,
          approvalId,
          now());
      jdbc.sql(
              "SET CONSTRAINTS ledger.bank_statement_lines_transaction_consistent,"
                  + " ledger.bank_statement_line_subjects_consistent IMMEDIATE")
          .update();
      for (UUID subject : subjects) {
        breakRecords
            .lockOpen(deposit ? BreakKind.MISSING_DEPOSIT : BreakKind.MISSING_PAYOUT_DEBIT, subject)
            .ifPresent(missing ->
                breaks.resolveAutomatically(
                    missing.id(),
                    Resolution.MATCHED_LATER,
                    "matched manually to line "
                        + stored.line().lineNo()
                        + " of the "
                        + file.businessDate().map(Object::toString).orElse("")
                        + " statement",
                    principal));
      }
      ReconciliationBreak resolved =
          breaks.matchedManually(
              b,
              approvalId,
              "matched to candidate "
                  + candidate.rank()
                  + " ("
                  + subjects.size()
                  + (single ? " subject" : " subjects")
                  + ") by approval "
                  + approvalId,
              principal);
      metrics.cashPosted(
          deposit ? StatementLineClass.DEPOSIT_MATCHED.name() : "PAYOUT_MATCHED", b.currency());
      return new ManualMatch(stored.id(), posted.value(), resolved);
    } catch (DataAccessException e) {
      String state = sqlState(e);
      if ("23505".equals(state) || "LL161".equals(state)) {
        throw notPossible(
            "subject " + subjectList + " cannot be matched to this line: " + rootMessage(e));
      }
      throw e;
    }
  }

  private MatchCandidate requireMatchable(ReconciliationBreak b, UUID candidateId) {
    if (!b.open()) {
      throw BreakService.alreadyResolved(b);
    }
    if (b.kind() != BreakKind.AMBIGUOUS_MATCH || b.fileKind() != FileKind.BANK_STATEMENT) {
      throw notPossible(
          "only the statement line of an AMBIGUOUS_MATCH bank statement break is matched"
              + " manually");
    }
    MatchCandidate candidate =
        candidates
            .find(candidateId)
            .filter(c -> c.breakId().equals(b.id()))
            .orElseThrow(() ->
                new ReconciliationException(
                    ReconciliationErrorCode.CANDIDATE_NOT_FOUND,
                    "candidate " + candidateId + " is not a candidate of break " + b.id()));
    if (!List.of(SubjectType.SETTLEMENT_BATCH, SubjectType.PAYOUT).contains(candidate.subjectType())
        || candidate.subjectIds().isEmpty()
        || candidate.subjectIds().size() > maxSubjects) {
      throw notPossible(
          "only a candidate of at most "
              + maxSubjects
              + " settlement batches or payouts is matched manually; resolve the break by"
              + " write-off or external fix");
    }
    return candidate;
  }

  private static ReconciliationException gone(UUID subject) {
    return notPossible("subject " + subject + " no longer exists");
  }

  private static ReconciliationException notPossible(String message) {
    return new ReconciliationException(ReconciliationErrorCode.MANUAL_MATCH_NOT_POSSIBLE, message);
  }

  private static String sqlState(Throwable e) {
    for (Throwable t = e; t != null; t = t.getCause()) {
      if (t instanceof SQLException s && s.getSQLState() != null) {
        return s.getSQLState();
      }
    }
    return null;
  }

  private static String rootMessage(Throwable e) {
    Throwable t = e;
    while (t.getCause() != null) {
      t = t.getCause();
    }
    return String.valueOf(t.getMessage());
  }

  private Instant now() {
    return clock.instant().truncatedTo(ChronoUnit.MICROS);
  }
}
