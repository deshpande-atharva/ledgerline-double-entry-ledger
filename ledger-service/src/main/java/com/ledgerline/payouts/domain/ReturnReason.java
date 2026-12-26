package com.ledgerline.payouts.domain;

/** Why a bank returned a payout. */
public enum ReturnReason {
  ACCOUNT_CLOSED,
  INVALID_DESTINATION,
  DESTINATION_FROZEN,
  OTHER;

  /** Whether the bank's reason means the destination cannot be paid again. */
  public boolean invalidatesDestination() {
    return this != OTHER;
  }
}
