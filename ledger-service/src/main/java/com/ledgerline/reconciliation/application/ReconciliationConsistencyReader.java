package com.ledgerline.reconciliation.application;

import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.application.ReviewItemSource;
import com.ledgerline.payments.domain.ReviewSeverity;
import com.ledgerline.reconciliation.domain.BreakKind;
import com.ledgerline.reconciliation.domain.OtherCashMovement;
import com.ledgerline.reconciliation.domain.OverdueSubject;
import com.ledgerline.reconciliation.domain.ReconciliationBreak;
import com.ledgerline.reconciliation.persistence.BreakRepository;
import com.ledgerline.reconciliation.persistence.InboundFileRepository;
import com.ledgerline.reconciliation.persistence.ReconciliationConsistencyQueries;
import java.time.Clock;
import java.time.Instant;
import java.util.EnumMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Reconciliation checks for the verifier and the review-items gauge. Violations: a settlement
 * clearing balance that differs from the undeposited closed batches, bank cash moved by bank
 * reconciliation transactions differently from the matched lines, a bank reconciliation transaction
 * that is not exactly one matched line's, a subject matched more than once, and a reconciled file
 * with an unclassified line. Review items: HIGH for closed batches without a matched deposit and
 * PAID payouts without a matched debit past their thresholds, breaks open past the threshold, and
 * open cash balance differences; MEDIUM for bank cash moved by other transactions than bank
 * reconciliation and adjustments.
 */
@Component
public class ReconciliationConsistencyReader implements ReviewItemSource {

  private static final int REVIEW_LIMIT = 10_000;

  private final ReconciliationConsistencyQueries queries;
  private final BreakRepository breaks;
  private final InboundFileRepository files;
  private final ReconciliationProperties properties;
  private final ReconciliationMetrics metrics;
  private final Clock clock;

  ReconciliationConsistencyReader(
      ReconciliationConsistencyQueries queries,
      BreakRepository breaks,
      InboundFileRepository files,
      ReconciliationProperties properties,
      ReconciliationMetrics metrics,
      Clock clock) {
    this.queries = queries;
    this.breaks = breaks;
    this.files = files;
    this.properties = properties;
    this.metrics = metrics;
    this.clock = clock;
  }

  @Override
  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Map<ReviewSeverity, Long> reviewItemCounts() {
    metrics.refresh(files, breaks, clock);
    Instant now = clock.instant();
    long high =
        queries
                .undepositedBatches(
                    null, now.minus(properties.depositOverdueThreshold()), REVIEW_LIMIT)
                .size()
            + queries
                .unclearedPayouts(
                    null, now.minus(properties.payoutDebitOverdueThreshold()), REVIEW_LIMIT)
                .size()
            + overdueOrCash(Optional.empty(), now).size()
            + waitingAmbiguous(Optional.empty(), now).size();
    long medium = queries.otherCashMovements(null).size();
    Map<ReviewSeverity, Long> counts = new EnumMap<>(ReviewSeverity.class);
    counts.put(ReviewSeverity.HIGH, high);
    counts.put(ReviewSeverity.MEDIUM, medium);
    return counts;
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> clearingIssues(LedgerId ledgerId, int limit) {
    return queries.clearingEquation(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> bankCashIssues(LedgerId ledgerId, int limit) {
    return queries.bankCashMovements(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> bankTransactionIssues(LedgerId ledgerId, int limit) {
    return queries.bankTransactions(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> lineSubjectIssues(LedgerId ledgerId, int limit) {
    return queries.lineSubjects(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> multipleMatchIssues(LedgerId ledgerId, int limit) {
    return queries.multipleMatches(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> approvalResolutionIssues(LedgerId ledgerId, int limit) {
    return queries.approvalResolutions(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> ambiguousCandidateIssues(LedgerId ledgerId, int limit) {
    return queries.ambiguousWithoutCandidates(ledgerId, limit);
  }

  /**
   * AMBIGUOUS_MATCH breaks waiting for a decision longer than the ambiguous threshold but not yet
   * past the general break age threshold (those are reported as overdue breaks).
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public List<ReconciliationBreak> waitingAmbiguousBreaks(LedgerId ledgerId, int limit) {
    List<ReconciliationBreak> found = waitingAmbiguous(Optional.of(ledgerId), clock.instant());
    return found.size() > limit ? found.subList(0, limit) : found;
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> classificationIssues(LedgerId ledgerId, int limit) {
    return queries.fileClassification(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<OverdueSubject> undepositedBatches(LedgerId ledgerId, int limit) {
    return queries.undepositedBatches(
        ledgerId.value(), clock.instant().minus(properties.depositOverdueThreshold()), limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<OverdueSubject> unclearedPayouts(LedgerId ledgerId, int limit) {
    return queries.unclearedPayouts(
        ledgerId.value(), clock.instant().minus(properties.payoutDebitOverdueThreshold()), limit);
  }

  /** Breaks open past the threshold, and every open cash balance difference. */
  @Transactional(propagation = Propagation.MANDATORY)
  public List<ReconciliationBreak> overdueBreaks(LedgerId ledgerId, int limit) {
    List<ReconciliationBreak> found = overdueOrCash(Optional.of(ledgerId), clock.instant());
    return found.size() > limit ? found.subList(0, limit) : found;
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<OtherCashMovement> otherCashMovements(LedgerId ledgerId) {
    return queries.otherCashMovements(ledgerId.value());
  }

  private List<ReconciliationBreak> waitingAmbiguous(Optional<LedgerId> ledgerId, Instant now) {
    return breaks.openOfKindBetween(
        ledgerId.map(LedgerId::value),
        BreakKind.AMBIGUOUS_MATCH.name(),
        now.minus(properties.breakAgeThreshold()),
        now.minus(properties.ambiguousBreakThreshold()),
        REVIEW_LIMIT);
  }

  private List<ReconciliationBreak> overdueOrCash(Optional<LedgerId> ledgerId, Instant now) {
    Optional<java.util.UUID> ledger = ledgerId.map(LedgerId::value);
    List<ReconciliationBreak> overdue =
        breaks.openBefore(ledger, now.minus(properties.breakAgeThreshold()), REVIEW_LIMIT);
    List<ReconciliationBreak> cash =
        breaks.openBefore(ledger, now.plusSeconds(1), REVIEW_LIMIT).stream()
            .filter(b -> b.kind() == BreakKind.CASH_BALANCE_DIFFERENCE)
            .filter(b -> !overdue.contains(b))
            .toList();
    return java.util.stream.Stream.concat(overdue.stream(), cash.stream()).toList();
  }
}
