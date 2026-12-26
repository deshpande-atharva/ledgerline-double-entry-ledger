package com.ledgerline.payouts.domain;

import com.ledgerline.shared.money.CurrencyCode;
import java.time.DayOfWeek;
import java.util.Objects;
import java.util.UUID;

/**
 * A merchant's payout settings. A WEEKLY schedule names a day of the week; a DAILY one does not.
 * The lag is the number of business days from the payout date to the expected arrival; the wallet
 * hold is the number of business days a wallet capture, fee or refund waits before it is payable.
 * The destination status is kept by the database: requested settings carry VALID.
 */
public record PayoutSettings(
    UUID merchantId,
    UUID ledgerId,
    CurrencyCode currency,
    PayoutSchedule schedule,
    DayOfWeek weeklyDay,
    String calendarCode,
    int payoutLagBusinessDays,
    long minimumPayoutMinor,
    Destination destination,
    boolean payoutsEnabled,
    int walletHoldBusinessDays,
    DestinationStatus destinationStatus) {

  public static final int MAX_LAG_BUSINESS_DAYS = 10;
  public static final int MAX_WALLET_HOLD_BUSINESS_DAYS = 30;

  public PayoutSettings {
    Objects.requireNonNull(merchantId, "merchantId");
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(currency, "currency");
    Objects.requireNonNull(schedule, "schedule");
    Objects.requireNonNull(calendarCode, "calendarCode");
    Objects.requireNonNull(destination, "destination");
    Objects.requireNonNull(destinationStatus, "destinationStatus");
    if ((schedule == PayoutSchedule.WEEKLY) != (weeklyDay != null)) {
      throw invalid("weeklyDay is required for a WEEKLY schedule and not allowed for DAILY");
    }
    if (payoutLagBusinessDays < 0 || payoutLagBusinessDays > MAX_LAG_BUSINESS_DAYS) {
      throw invalid("payoutLagBusinessDays must be between 0 and " + MAX_LAG_BUSINESS_DAYS);
    }
    if (walletHoldBusinessDays < 0 || walletHoldBusinessDays > MAX_WALLET_HOLD_BUSINESS_DAYS) {
      throw invalid(
          "walletHoldBusinessDays must be between 0 and " + MAX_WALLET_HOLD_BUSINESS_DAYS);
    }
    if (minimumPayoutMinor <= 0) {
      throw invalid("minimumPayout must be positive");
    }
  }

  private static PayoutException invalid(String message) {
    return new PayoutException(PayoutErrorCode.INVALID_PAYOUT_SETTINGS, message);
  }
}
