package com.ledgerline.settlement.application;

import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.application.PaymentAdminService;
import com.ledgerline.payments.application.ReviewItemSource;
import com.ledgerline.payments.domain.Processor;
import com.ledgerline.payments.domain.ReviewSeverity;
import com.ledgerline.settlement.domain.BusinessCalendar;
import com.ledgerline.settlement.domain.SettlementDates;
import com.ledgerline.settlement.domain.SettlementTerms;
import com.ledgerline.settlement.persistence.SettlementBatchRepository;
import com.ledgerline.settlement.persistence.SettlementConsistencyQueries;
import com.ledgerline.settlement.persistence.SettlementReferenceRepository;
import java.time.Clock;
import java.time.Instant;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.function.Predicate;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Settlement checks for the verifier and the review-items gauge. Violations: a source settled more
 * than once, closed batch totals that differ from their items, a SETTLEMENT posting that differs
 * from its batch, and a processor receivable that differs from captures less refunds less settled
 * grosses. Review items: captured or refunded card items still unassigned past their settlement
 * date by more than the overdue threshold (HIGH), meaning settlement is not running.
 */
@Component
public class SettlementConsistencyReader implements ReviewItemSource {

  private final SettlementConsistencyQueries queries;
  private final SettlementBatchRepository batches;
  private final SettlementReferenceRepository references;
  private final PaymentAdminService payments;
  private final SettlementSettings settings;
  private final SettlementMetrics metrics;
  private final Clock clock;

  SettlementConsistencyReader(
      SettlementConsistencyQueries queries,
      SettlementBatchRepository batches,
      SettlementReferenceRepository references,
      PaymentAdminService payments,
      SettlementSettings settings,
      SettlementMetrics metrics,
      Clock clock) {
    this.queries = queries;
    this.batches = batches;
    this.references = references;
    this.payments = payments;
    this.settings = settings;
    this.metrics = metrics;
    this.clock = clock;
  }

  /** Overdue unassigned items of one processor. */
  public record OverdueItems(
      String integrationCode, Processor processor, LocalDate settlingOnOrBefore, long count) {}

  @Override
  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Map<ReviewSeverity, Long> reviewItemCounts() {
    long overdue = overdue(p -> true).stream().mapToLong(OverdueItems::count).sum();
    metrics.overdue(overdue);
    return Map.of(ReviewSeverity.HIGH, overdue);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> duplicateSourceIssues(LedgerId ledgerId, int limit) {
    return queries.duplicateSources(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> batchTotalIssues(LedgerId ledgerId, int limit) {
    return queries.batchTotals(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> settlementPostingIssues(LedgerId ledgerId, int limit) {
    return queries.settlementPostings(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> receivableIssues(LedgerId ledgerId, int limit) {
    return queries.receivableEquation(ledgerId, limit);
  }

  /** The ledger's processors with overdue unassigned items, in the caller's transaction. */
  @Transactional(propagation = Propagation.MANDATORY)
  public List<OverdueItems> overdueItems(LedgerId ledgerId) {
    return overdue(p -> p.ledgerId().equals(ledgerId));
  }

  private List<OverdueItems> overdue(Predicate<Processor> include) {
    Instant now = clock.instant();
    List<OverdueItems> found = new ArrayList<>();
    for (SettlementTerms terms : references.allTerms()) {
      Optional<BusinessCalendar> calendar = references.calendar(terms.calendarCode());
      if (calendar.isEmpty()) {
        continue;
      }
      LocalDate lastOverdueDate =
          now.minus(settings.overdueThreshold())
              .atZone(calendar.get().zone())
              .toLocalDate()
              .minusDays(1);
      Instant before = SettlementDates.settledBefore(lastOverdueDate, terms, calendar.get());
      for (Processor processor : payments.processorsOfIntegration(terms.integrationId())) {
        if (!processor.currency().equals(terms.currency()) || !include.test(processor)) {
          continue;
        }
        long count = batches.countSettleable(processor.id().value(), before);
        if (count > 0) {
          found.add(new OverdueItems(processor.code(), processor, lastOverdueDate, count));
        }
      }
    }
    return found;
  }
}
