package com.ledgerline.reconciliation.domain;

import java.util.Optional;

/**
 * The classification of a payout status line. Only APPLIED changes a payout; every anomaly is a
 * break and changes nothing.
 */
public enum StatusLineClass {
  APPLIED,
  ALREADY_RECORDED,
  AMOUNT_MISMATCH,
  UNEXPECTED_IN_STATUS,
  DUPLICATE_IN_STATUS,
  OUTCOME_CONFLICT;

  public Optional<BreakKind> breakKind() {
    return switch (this) {
      case APPLIED, ALREADY_RECORDED -> Optional.empty();
      default -> Optional.of(BreakKind.valueOf(name()));
    };
  }
}
