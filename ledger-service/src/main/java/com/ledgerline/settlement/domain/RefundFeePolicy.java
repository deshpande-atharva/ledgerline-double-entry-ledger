package com.ledgerline.settlement.domain;

/**
 * Whether a processor charges its fee on refunds. No policy returns the fee of a refunded capture.
 */
public enum RefundFeePolicy {
  /** Refunds carry no processor fee. */
  NONE,
  /** Refunds are charged the schedule on the refunded amount. */
  CHARGE
}
