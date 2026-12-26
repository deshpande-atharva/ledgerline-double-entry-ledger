package com.ledgerline.payouts.domain;

/** How often a merchant is paid. */
public enum PayoutSchedule {
  /** Every business day of the merchant's calendar. */
  DAILY,
  /** Once a week on a day of the week; a holiday moves the payout to the next business day. */
  WEEKLY
}
