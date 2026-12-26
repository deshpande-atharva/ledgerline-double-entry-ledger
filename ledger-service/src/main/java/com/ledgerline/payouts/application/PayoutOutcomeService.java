package com.ledgerline.payouts.application;

import com.ledgerline.ledger.application.PayoutPostings;
import com.ledgerline.ledger.application.PayoutPostings.PostedPayout;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payouts.domain.Payout;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutException;
import com.ledgerline.payouts.domain.PayoutStatus;
import com.ledgerline.payouts.domain.ReturnReason;
import com.ledgerline.payouts.persistence.PayableItemRepository;
import com.ledgerline.payouts.persistence.PayoutRepository;
import com.ledgerline.payouts.persistence.PayoutSettingsRepository;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.Objects;
import java.util.UUID;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;

/**
 * The outcomes of payouts: PAID or RETURNED for a SUBMITTED payout, CANCELED for a CREATED one.
 *
 * <p>Each locks the payout row first and then posts, following the global lock order. A request for
 * the state the payout is already in (with the same return reason) changes nothing and returns the
 * payout, so a retried request is safe; any other transition is refused.
 */
@Service
public class PayoutOutcomeService {

  private final PayoutRepository payouts;
  private final PayableItemRepository merchants;
  private final PayoutSettingsRepository settings;
  private final PayoutPostings postings;
  private final PayoutEvents events;
  private final PayoutMetrics metrics;
  private final PayoutBackstop backstop;
  private final Clock clock;

  PayoutOutcomeService(
      PayoutRepository payouts,
      PayableItemRepository merchants,
      PayoutSettingsRepository settings,
      PayoutPostings postings,
      PayoutEvents events,
      PayoutMetrics metrics,
      PayoutBackstop backstop,
      Clock clock) {
    this.payouts = payouts;
    this.merchants = merchants;
    this.settings = settings;
    this.postings = postings;
    this.events = events;
    this.metrics = metrics;
    this.backstop = backstop;
    this.clock = clock;
  }

  /** A payout and whether this request changed it. */
  public record Outcome(Payout payout, boolean changed) {}

  /**
   * Records that the bank paid a SUBMITTED payout. No posting: bank cash waits for its statement.
   */
  @Transactional
  public Outcome markPaid(LedgerId ledgerId, UUID payoutId, PrincipalId principal) {
    Payout p = lock(ledgerId, payoutId);
    if (p.status() == PayoutStatus.PAID) {
      return new Outcome(p, false);
    }
    require(p, PayoutStatus.SUBMITTED, PayoutStatus.PAID);
    payouts.markPaid(p.id(), principal, now());
    return reached(ledgerId, p.id(), PayoutBackstop.Operation.MARK_PAID);
  }

  /**
   * Records that the bank returned a SUBMITTED payout: posts its PAYOUT_REVERSAL and releases its
   * items for a later payout. A return for a closed, invalid or frozen destination also marks the
   * merchant's destination INVALID, if it is still the one the payout was made to, so that the
   * released items are not paid to it again. Locks: payout row, then the posting engine's, then the
   * settings row, which no other operation locks together with ledger rows.
   */
  @Transactional
  public Outcome markReturned(
      LedgerId ledgerId, UUID payoutId, ReturnReason reason, PrincipalId principal) {
    Objects.requireNonNull(reason, "reason");
    Payout p = lock(ledgerId, payoutId);
    if (p.status() == PayoutStatus.RETURNED && p.returnReason().orElseThrow() == reason) {
      return new Outcome(p, false);
    }
    require(p, PayoutStatus.SUBMITTED, PayoutStatus.RETURNED);
    PostedPayout reversal = reverse(p, principal, "returned");
    payouts.markReturned(
        p.id(), reason, reversal.transactionId().value(), principal, reversal.effectiveAt());
    payouts.releaseItems(p.id(), reversal.effectiveAt());
    if (reason.invalidatesDestination()) {
      settings.invalidateDestination(
          p.merchantId(), p.id(), p.destinationToken(), reversal.effectiveAt());
    }
    Outcome outcome = reached(ledgerId, p.id(), PayoutBackstop.Operation.MARK_RETURNED);
    metrics.returned(p.currency().value(), reason.name());
    return outcome;
  }

  /**
   * Cancels a CREATED payout before it is submitted: posts its PAYOUT_REVERSAL and releases its
   * items.
   */
  @Transactional
  public Outcome cancel(LedgerId ledgerId, UUID payoutId, PrincipalId principal) {
    Payout p = lock(ledgerId, payoutId);
    if (p.status() == PayoutStatus.CANCELED) {
      return new Outcome(p, false);
    }
    require(p, PayoutStatus.CREATED, PayoutStatus.CANCELED);
    PostedPayout reversal = reverse(p, principal, "canceled");
    payouts.markCanceled(
        p.id(), reversal.transactionId().value(), principal, reversal.effectiveAt());
    payouts.releaseItems(p.id(), reversal.effectiveAt());
    return reached(ledgerId, p.id(), PayoutBackstop.Operation.CANCEL);
  }

  private PostedPayout reverse(Payout p, PrincipalId principal, String why) {
    UUID payable =
        merchants
            .merchant(p.merchantId())
            .orElseThrow(() -> new IllegalStateException("no merchant " + p.merchantId()))
            .payableAccountId();
    return postings.postReversal(
        principal,
        LedgerId.of(p.ledgerId()),
        AccountId.of(payable),
        p.currency(),
        p.amountMinor(),
        "Payout " + p.id() + " " + why,
        "payout:" + p.id());
  }

  private Outcome reached(LedgerId ledgerId, UUID payoutId, PayoutBackstop.Operation operation) {
    Payout p = payouts.find(payoutId).orElseThrow();
    events.reached(p);
    backstop.checkNow(ledgerId, payoutId, operation);
    metrics.transition(p.status().name());
    return new Outcome(p, true);
  }

  private Payout lock(LedgerId ledgerId, UUID payoutId) {
    return payouts
        .lock(payoutId)
        .filter(p -> p.ledgerId().equals(ledgerId.value()))
        .orElseThrow(() ->
            new PayoutException(
                PayoutErrorCode.PAYOUT_NOT_FOUND, "payout " + payoutId + " does not exist"));
  }

  private static void require(Payout p, PayoutStatus from, PayoutStatus to) {
    if (p.status() != from) {
      throw new PayoutException(
          PayoutErrorCode.INVALID_PAYOUT_TRANSITION,
          "payout %s is %s; only a %s payout can become %s"
              .formatted(p.id(), p.status(), from, to));
    }
  }

  private Instant now() {
    return clock.instant().truncatedTo(ChronoUnit.MICROS);
  }
}
