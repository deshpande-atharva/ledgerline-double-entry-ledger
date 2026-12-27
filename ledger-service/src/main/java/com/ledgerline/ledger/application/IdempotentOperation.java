package com.ledgerline.ledger.application;

/** The financially effective operations that require an idempotency key. */
public enum IdempotentOperation {
  POST_TRANSACTION,
  REVERSE_TRANSACTION,
  AUTHORIZE_HOLD,
  CAPTURE_HOLD,
  RELEASE_HOLD,
  CONVERT_FX,
  PROPOSE_APPROVAL,
  DECIDE_APPROVAL
}
