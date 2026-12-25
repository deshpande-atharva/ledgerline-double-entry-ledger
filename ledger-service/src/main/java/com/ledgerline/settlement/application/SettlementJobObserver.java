package com.ledgerline.settlement.application;

import com.ledgerline.settlement.domain.SettlementBatch;

/**
 * Called inside the settlement job's transactions. The default does nothing; a replacement bean can
 * fail a transaction at these points to exercise restarts.
 */
public interface SettlementJobObserver {

  SettlementJobObserver NONE = new SettlementJobObserver() {};

  /** After a chunk's items were inserted, before the chunk commits. */
  default void itemsWritten(SettlementRun run, int inserted) {}

  /** After a batch was closed and posted, before the closing transaction commits. */
  default void beforeCloseCommit(SettlementBatch batch) {}
}
