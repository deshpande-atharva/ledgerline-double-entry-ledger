package com.ledgerline.settlement.domain;

/**
 * OPEN takes items. CLOSING and CLOSED are set by the closing transaction, which freezes the totals
 * and posts the batch; CLOSING is never committed.
 */
public enum SettlementBatchStatus {
  OPEN,
  CLOSING,
  CLOSED
}
