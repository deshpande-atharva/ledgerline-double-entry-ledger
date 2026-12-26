package com.ledgerline.payouts.domain;

/** Why a bank returned a payout. */
public enum ReturnReason {
  ACCOUNT_CLOSED,
  INVALID_DESTINATION,
  DESTINATION_FROZEN,
  OTHER
}
