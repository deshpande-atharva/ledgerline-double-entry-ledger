package io.ledgerline.simulator;

/** An outcome the simulated bank plants in a payout status file, recorded in its label file. */
public enum PayoutOutcome {
  /** The payout is returned because the destination account is closed. */
  RETURNED_ACCOUNT_CLOSED,
  /** The payout is returned because the destination is invalid. */
  RETURNED_INVALID_DESTINATION,
  /** The payout is reported paid with an amount other than the instructed one. */
  AMOUNT_ALTERED,
  /** The payout is left out of the status file. */
  MISSING,
  /** A paid payout the file never instructed is reported after this one. */
  UNKNOWN_EXTRA,
  /** The payout's status line is reported twice. */
  DUPLICATE_LINE
}
