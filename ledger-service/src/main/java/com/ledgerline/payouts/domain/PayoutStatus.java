package com.ledgerline.payouts.domain;

/** The life of a payout: CREATED, then SUBMITTED in a file, then PAID or RETURNED; or CANCELED. */
public enum PayoutStatus {
  CREATED,
  SUBMITTED,
  PAID,
  RETURNED,
  CANCELED;

  public boolean isFinal() {
    return this == PAID || this == RETURNED || this == CANCELED;
  }

  /** Whether the payout's items are released for a later payout. */
  public boolean releasesItems() {
    return this == RETURNED || this == CANCELED;
  }
}
