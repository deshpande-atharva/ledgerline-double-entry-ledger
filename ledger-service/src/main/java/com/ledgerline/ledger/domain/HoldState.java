package com.ledgerline.ledger.domain;

/** A hold starts AUTHORIZED and ends in exactly one terminal state. */
public enum HoldState {
  AUTHORIZED,
  CAPTURED,
  RELEASED,
  EXPIRED;

  public boolean terminal() {
    return this != AUTHORIZED;
  }

  /** Whether a hold in this state may move to {@code next}. */
  public boolean canMoveTo(HoldState next) {
    return this == AUTHORIZED && next.terminal();
  }
}
