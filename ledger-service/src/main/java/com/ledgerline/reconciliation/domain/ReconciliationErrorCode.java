package com.ledgerline.reconciliation.domain;

/** Error codes of the reconciliation module. */
public enum ReconciliationErrorCode {
  INBOUND_FILE_NOT_FOUND,
  INVALID_INBOUND_FILE,
  INBOUND_FILE_TOO_LARGE,
  RECONCILIATION_NOT_READY,
  RECONCILIATION_JOB_RUNNING,
  BREAK_NOT_FOUND,
  BREAK_ALREADY_RESOLVED,
  INVALID_BREAK_RESOLUTION
}
