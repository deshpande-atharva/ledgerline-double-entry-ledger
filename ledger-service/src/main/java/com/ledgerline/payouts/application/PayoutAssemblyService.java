package com.ledgerline.payouts.application;

import com.ledgerline.ledger.application.PayoutPostings;
import com.ledgerline.ledger.application.PayoutPostings.PostedPayout;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.payouts.domain.DestinationStatus;
import com.ledgerline.payouts.domain.PayableItem;
import com.ledgerline.payouts.domain.Payout;
import com.ledgerline.payouts.domain.PayoutDates;
import com.ledgerline.payouts.domain.PayoutEligibility;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.payouts.domain.PayoutMerchant;
import com.ledgerline.payouts.domain.PayoutSettings;
import com.ledgerline.payouts.persistence.PayableItemRepository;
import com.ledgerline.payouts.persistence.PayableItemRepository.Unassigned;
import com.ledgerline.payouts.persistence.PayoutRepository;
import com.ledgerline.payouts.persistence.PayoutRepository.NewPayout;
import com.ledgerline.payouts.persistence.PayoutSettingsRepository;
import com.ledgerline.settlement.domain.BusinessCalendar;
import java.time.LocalDate;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.beans.factory.ObjectProvider;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Propagation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Assembles one merchant's payout for a payout date, in the caller's transaction.
 *
 * <p>The merchant's payout advisory lock is taken first, so assemblies of one merchant never
 * interleave; then the payout's posting takes the ledger's locks. Under that lock, a merchant that
 * already has a live payout for the date gets no second one, and the partial unique indexes on
 * payouts (merchant, date) and on active payout items (source transaction) reject a duplicate even
 * without the lock.
 */
@Service
public class PayoutAssemblyService {

  /** What assembling a merchant on a payout date did. */
  public enum Outcome {
    CREATED,
    NOT_A_PAYOUT_DATE,
    DISABLED,
    DESTINATION_INVALID,
    ALREADY_ASSEMBLED,
    NO_ITEMS,
    NOT_POSITIVE,
    BELOW_MINIMUM,
    INSUFFICIENT_BALANCE;

    /** Whether the merchant was due a payout on the date but received none. */
    public boolean carriesForward() {
      return this == DISABLED
          || this == DESTINATION_INVALID
          || this == NO_ITEMS
          || this == NOT_POSITIVE
          || this == BELOW_MINIMUM
          || this == INSUFFICIENT_BALANCE;
    }
  }

  /** An assembly's outcome and, when one was created, the payout. */
  public record Result(Outcome outcome, Optional<Payout> payout) {}

  private final JdbcClient jdbc;
  private final PayoutSettingsRepository settings;
  private final PayableItemRepository items;
  private final PayoutRepository payouts;
  private final PayoutPostings postings;
  private final PayoutCalendars calendars;
  private final PayoutEvents events;
  private final PayoutMetrics metrics;
  private final PayoutBackstop backstop;
  private final ObjectProvider<PayoutJobObserver> observer;

  PayoutAssemblyService(
      JdbcClient jdbc,
      PayoutSettingsRepository settings,
      PayableItemRepository items,
      PayoutRepository payouts,
      PayoutPostings postings,
      PayoutCalendars calendars,
      PayoutEvents events,
      PayoutMetrics metrics,
      PayoutBackstop backstop,
      ObjectProvider<PayoutJobObserver> observer) {
    this.jdbc = jdbc;
    this.settings = settings;
    this.items = items;
    this.payouts = payouts;
    this.postings = postings;
    this.calendars = calendars;
    this.events = events;
    this.metrics = metrics;
    this.backstop = backstop;
    this.observer = observer;
  }

  /**
   * Assembles the merchant's payout for the run's date, if it is due one: the merchant's payable
   * items in no active payout that are eligible on the date, when they sum to at least the minimum
   * and the merchant payable can fund them.
   */
  @Transactional(propagation = Propagation.MANDATORY)
  public Result assemble(PayoutRun run, UUID merchantId) {
    jdbc.sql("SELECT pg_advisory_xact_lock(hashtextextended(:key, 0))")
        .param("key", "payout-merchant:" + merchantId)
        .query()
        .singleRow();
    PayoutSettings s =
        settings
            .find(merchantId)
            .orElseThrow(() ->
                new PayoutException(
                    PayoutErrorCode.PAYOUT_SETTINGS_NOT_FOUND,
                    "merchant " + merchantId + " has no payout settings"));
    BusinessCalendar calendar = calendars.calendar(s.calendarCode());
    LocalDate date = run.payoutDate();
    if (!PayoutDates.isPayoutDate(s.schedule(), s.weeklyDay(), calendar, date)) {
      return none(Outcome.NOT_A_PAYOUT_DATE);
    }
    if (payouts.liveExists(merchantId, date)) {
      return none(Outcome.ALREADY_ASSEMBLED);
    }
    if (!s.payoutsEnabled()) {
      return carried(run, Outcome.DISABLED);
    }
    if (s.destinationStatus() == DestinationStatus.INVALID) {
      return carried(run, Outcome.DESTINATION_INVALID);
    }
    List<PayableItem> eligible =
        items.unassigned(merchantId).stream()
            .filter(u ->
                PayoutEligibility.eligible(
                    u.item(), u.settledAt(), s.walletHoldBusinessDays(), calendar, date))
            .map(Unassigned::item)
            .toList();
    if (eligible.isEmpty()) {
      return carried(run, Outcome.NO_ITEMS);
    }
    long amount = 0;
    for (PayableItem item : eligible) {
      amount = Math.addExact(amount, item.merchantAmountMinor());
    }
    if (amount <= 0) {
      return carried(run, Outcome.NOT_POSITIVE);
    }
    if (amount < s.minimumPayoutMinor()) {
      return carried(run, Outcome.BELOW_MINIMUM);
    }
    PayoutMerchant merchant =
        items.merchant(merchantId).orElseThrow(() -> new IllegalStateException("no merchant"));
    AccountId payable = AccountId.of(merchant.payableAccountId());
    if (postings.availableMinor(payable) < amount) {
      return carried(run, Outcome.INSUFFICIENT_BALANCE);
    }
    UUID payoutId = UUID.randomUUID();
    PostedPayout posted =
        postings.postPayout(
            run.principal(),
            run.ledgerId(),
            payable,
            run.currency().code(),
            amount,
            "Payout to merchant " + merchant.code() + " for " + date,
            "payout:" + payoutId);
    if (posted.payableAvailableMinor() < 0) {
      throw new PayoutException(
          PayoutErrorCode.INSUFFICIENT_MERCHANT_BALANCE,
          "payout of %d would leave the payable of merchant %s at %d"
              .formatted(amount, merchantId, posted.payableAvailableMinor()));
    }
    payouts.insert(
        new NewPayout(
            payoutId,
            run.ledgerId().value(),
            merchantId,
            run.currency().code(),
            date,
            PayoutDates.expectedArrival(date, s.payoutLagBusinessDays(), calendar),
            amount,
            eligible.size(),
            s.destination().token(),
            s.destination().last4(),
            posted.transactionId().value(),
            run.principal(),
            posted.effectiveAt()));
    payouts.insertItems(payoutId, eligible);
    Payout payout = payouts.find(payoutId).orElseThrow();
    events.reached(payout);
    backstop.checkNow(run.ledgerId(), payoutId, PayoutBackstop.Operation.ASSEMBLE);
    observer.getIfAvailable(() -> PayoutJobObserver.NONE).payoutAssembled(payout);
    metrics.created(run.currency().code().value(), amount);
    metrics.transition(payout.status().name());
    return new Result(Outcome.CREATED, Optional.of(payout));
  }

  private Result carried(PayoutRun run, Outcome outcome) {
    metrics.carriedForward(run.currency().code().value(), outcome.name());
    return none(outcome);
  }

  private static Result none(Outcome outcome) {
    return new Result(outcome, Optional.empty());
  }
}
