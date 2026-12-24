package com.ledgerline.payments.domain;

/**
 * Refund states. PROCESSING and UNKNOWN refunds reserve their amount against the captured amount;
 * only a SUCCEEDED refund has a ledger effect; a FAILED refund releases its reservation.
 */
public enum RefundStatus {
  PROCESSING,
  SUCCEEDED,
  FAILED,
  UNKNOWN;

  /** Whether the refund's amount counts against the captured amount. */
  public boolean reserves() {
    return this != FAILED;
  }

  public boolean terminal() {
    return this == SUCCEEDED || this == FAILED;
  }

  public boolean canMoveTo(RefundStatus next) {
    return switch (this) {
      case PROCESSING -> next == SUCCEEDED || next == FAILED || next == UNKNOWN;
      case UNKNOWN -> next == SUCCEEDED || next == FAILED;
      case SUCCEEDED, FAILED -> false;
    };
  }
}
