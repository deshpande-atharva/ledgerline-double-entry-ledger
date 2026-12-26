package com.ledgerline.payouts.domain;

import com.ledgerline.settlement.domain.BusinessCalendar;
import java.time.Instant;
import java.time.LocalDate;
import java.util.Optional;

/**
 * When a payable item may be paid out. A card capture or refund is payable once its settlement
 * batch has closed, from the batch's closing day; a wallet capture, fee or refund from its
 * effective day plus the merchant's wallet hold in business days.
 */
public final class PayoutEligibility {

  private PayoutEligibility() {}

  /**
   * The first date the item is payable, or empty while a card item is not in a closed settlement
   * batch.
   */
  public static Optional<LocalDate> payableOn(
      PayableItem item,
      Optional<Instant> settledAt,
      int walletHoldBusinessDays,
      BusinessCalendar calendar) {
    if (item.card()) {
      return settledAt.map(at -> at.atZone(calendar.zone()).toLocalDate());
    }
    return Optional.of(
        PayoutDates.walletPayableOn(item.effectiveAt(), walletHoldBusinessDays, calendar));
  }

  /**
   * Whether a payout made on {@code payoutDate} may include the item. A card item needs only its
   * closed batch: a batch that closed after the payout date still makes the item payable on a
   * payout assembled later for that date, as the database checks it.
   */
  public static boolean eligible(
      PayableItem item,
      Optional<Instant> settledAt,
      int walletHoldBusinessDays,
      BusinessCalendar calendar,
      LocalDate payoutDate) {
    if (item.card()) {
      return settledAt.isPresent();
    }
    return !PayoutDates.walletPayableOn(item.effectiveAt(), walletHoldBusinessDays, calendar)
        .isAfter(payoutDate);
  }
}
