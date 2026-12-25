package com.ledgerline.settlement.domain;

/** What a settled item is: a confirmed card capture (positive gross) or refund (negative gross). */
public enum SettlementItemKind {
  CAPTURE,
  REFUND
}
