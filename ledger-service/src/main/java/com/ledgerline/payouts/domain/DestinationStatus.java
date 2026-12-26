package com.ledgerline.payouts.domain;

/**
 * Whether a merchant's payout destination may be paid. A destination becomes INVALID when a payout
 * to it is returned as closed, invalid or frozen; only a new destination token makes it VALID.
 */
public enum DestinationStatus {
  VALID,
  INVALID
}
