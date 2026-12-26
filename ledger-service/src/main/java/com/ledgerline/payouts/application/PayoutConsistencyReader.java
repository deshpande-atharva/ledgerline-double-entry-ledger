package com.ledgerline.payouts.application;

import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.application.ReviewItemSource;
import com.ledgerline.payments.domain.ReviewSeverity;
import com.ledgerline.payouts.domain.Payout;
import com.ledgerline.payouts.domain.PayoutDates;
import com.ledgerline.payouts.domain.PayoutEligibility;
import com.ledgerline.payouts.domain.PayoutSettings;
import com.ledgerline.payouts.persistence.PayableItemRepository;
import com.ledgerline.payouts.persistence.PayableItemRepository.Unassigned;
import com.ledgerline.payouts.persistence.PayoutConsistencyQueries;
import com.ledgerline.payouts.persistence.PayoutRepository;
import com.ledgerline.payouts.persistence.PayoutSettingsRepository;
import com.ledgerline.payouts.persistence.PayoutSettingsRepository.LedgerCurrency;
import com.ledgerline.settlement.domain.BusinessCalendar;
import java.time.Clock;
import java.time.Instant;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Payout checks for the verifier and the review-items gauge. Violations: a source transaction in
 * more than one active payout, a payout that differs from its items, a payout posting that differs
 * from its payout (or one without a payout), a merchant payable its movements do not explain, a
 * payouts-in-transit balance that differs from the live payouts, and a file that differs from its
 * payouts. Review items (HIGH): payouts SUBMITTED past the threshold without an outcome, and
 * enabled merchants whose payable items have waited past the payout date that should have paid them
 * by more than the threshold, while they sum to a payable amount.
 */
@Component
public class PayoutConsistencyReader implements ReviewItemSource {

  private final PayoutConsistencyQueries queries;
  private final PayoutRepository payouts;
  private final PayoutSettingsRepository settings;
  private final PayableItemRepository items;
  private final PayoutCalendars calendars;
  private final PayoutProperties properties;
  private final PayoutMetrics metrics;
  private final Clock clock;

  PayoutConsistencyReader(
      PayoutConsistencyQueries queries,
      PayoutRepository payouts,
      PayoutSettingsRepository settings,
      PayableItemRepository items,
      PayoutCalendars calendars,
      PayoutProperties properties,
      PayoutMetrics metrics,
      Clock clock) {
    this.queries = queries;
    this.payouts = payouts;
    this.settings = settings;
    this.items = items;
    this.calendars = calendars;
    this.properties = properties;
    this.metrics = metrics;
    this.clock = clock;
  }

  /** A merchant whose eligible items wait past the payout date that should have paid them. */
  public record OverdueMerchant(UUID merchantId, LocalDate dueOn, int items, long eligibleMinor) {}

  @Override
  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Map<ReviewSeverity, Long> reviewItemCounts() {
    Instant now = clock.instant();
    long submitted = payouts.submittedBefore(now.minus(properties.submittedOverdueThreshold()));
    long eligible = 0;
    for (LedgerCurrency lc : settings.enabledLedgerCurrencies()) {
      eligible += overdue(settings.ofLedger(lc.ledgerId(), lc.currency()), now).size();
    }
    metrics.submittedOverdue(submitted);
    metrics.eligibleOverdue(eligible);
    return Map.of(ReviewSeverity.HIGH, submitted + eligible);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> duplicateActiveItemIssues(LedgerId ledgerId, int limit) {
    return queries.duplicateActiveItems(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> payoutTotalIssues(LedgerId ledgerId, int limit) {
    return queries.payoutTotals(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> payoutPostingIssues(LedgerId ledgerId, int limit) {
    return queries.payoutPostings(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> merchantEquationIssues(LedgerId ledgerId, int limit) {
    return queries.merchantEquation(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> inTransitIssues(LedgerId ledgerId, int limit) {
    return queries.inTransitEquation(ledgerId, limit);
  }

  @Transactional(propagation = Propagation.MANDATORY)
  public List<ConsistencyIssue> fileTotalIssues(LedgerId ledgerId, int limit) {
    return queries.fileTotals(ledgerId, limit);
  }

  /** The ledger's payouts SUBMITTED past the threshold, in the caller's transaction. */
  @Transactional(propagation = Propagation.MANDATORY)
  public List<Payout> submittedOverdue(LedgerId ledgerId, int limit) {
    return payouts.submittedBefore(
        ledgerId.value(), clock.instant().minus(properties.submittedOverdueThreshold()), limit);
  }

  /** The ledger's enabled merchants with overdue eligible items, in the caller's transaction. */
  @Transactional(propagation = Propagation.MANDATORY)
  public List<OverdueMerchant> eligibleOverdue(LedgerId ledgerId) {
    Instant now = clock.instant();
    List<OverdueMerchant> found = new ArrayList<>();
    for (LedgerCurrency lc : settings.enabledLedgerCurrencies()) {
      if (lc.ledgerId().equals(ledgerId.value())) {
        found.addAll(overdue(settings.ofLedger(lc.ledgerId(), lc.currency()), now));
      }
    }
    return found;
  }

  private List<OverdueMerchant> overdue(List<PayoutSettings> merchants, Instant now) {
    List<OverdueMerchant> found = new ArrayList<>();
    for (PayoutSettings s : merchants) {
      if (!s.payoutsEnabled()) {
        continue;
      }
      BusinessCalendar calendar = calendars.calendar(s.calendarCode());
      LocalDate today = now.atZone(calendar.zone()).toLocalDate();
      LocalDate overdueBefore =
          now.minus(properties.eligibleOverdueThreshold()).atZone(calendar.zone()).toLocalDate();
      long eligibleMinor = 0;
      int count = 0;
      LocalDate oldestDue = null;
      for (Unassigned u : items.unassigned(s.merchantId())) {
        Optional<LocalDate> payableOn =
            PayoutEligibility.payableOn(
                u.item(), u.settledAt(), s.walletHoldBusinessDays(), calendar);
        if (payableOn.isEmpty() || payableOn.get().isAfter(today)) {
          continue;
        }
        eligibleMinor = Math.addExact(eligibleMinor, u.item().merchantAmountMinor());
        LocalDate due =
            PayoutDates.nextPayoutDate(s.schedule(), s.weeklyDay(), calendar, payableOn.get());
        if (due.isBefore(overdueBefore)) {
          count++;
          oldestDue = oldestDue == null || due.isBefore(oldestDue) ? due : oldestDue;
        }
      }
      if (count > 0 && eligibleMinor > 0 && eligibleMinor >= s.minimumPayoutMinor()) {
        found.add(new OverdueMerchant(s.merchantId(), oldestDue, count, eligibleMinor));
      }
    }
    return found;
  }
}
