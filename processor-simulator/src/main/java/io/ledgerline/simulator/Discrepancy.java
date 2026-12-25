package io.ledgerline.simulator;

/** A difference planted in a settlement report, recorded in its ground-truth label file. */
public enum Discrepancy {
  /** The applied operation is left out of the report. */
  MISSING,
  /** The row is reported twice. */
  DUPLICATED,
  /** The gross differs from what was applied; the net follows it. */
  AMOUNT_MISMATCH,
  /** The fee differs from the schedule; the net follows it. */
  FEE_MISMATCH,
  /** The row is reported one business day after its settlement date. */
  TIMING_SHIFT,
  /** A row the simulator never applied is reported after this one. */
  UNKNOWN_EXTRA,
  /** The row carries a currency other than the one applied. */
  CURRENCY_MISMATCH
}
