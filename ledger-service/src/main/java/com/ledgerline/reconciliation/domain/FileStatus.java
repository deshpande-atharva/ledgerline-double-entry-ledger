package com.ledgerline.reconciliation.domain;

/**
 * The life of an inbound file: RECEIVED when registered, then PARSED (every line staged) or
 * REJECTED (nothing staged), and RECONCILED once every staged line is classified.
 */
public enum FileStatus {
  RECEIVED,
  PARSED,
  RECONCILED,
  REJECTED
}
