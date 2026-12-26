package com.ledgerline.payouts.application;

import com.ledgerline.payouts.domain.Payout;
import com.ledgerline.payouts.domain.PayoutFile;

/**
 * Called inside the payout jobs' transactions. The default does nothing; a replacement bean can
 * fail a transaction at these points to exercise restarts.
 */
public interface PayoutJobObserver {

  PayoutJobObserver NONE = new PayoutJobObserver() {};

  /** After a payout, its items and its posting were written, before its transaction commits. */
  default void payoutAssembled(Payout payout) {}

  /** After a payout file was recorded and its payouts submitted, before that commits. */
  default void fileRecorded(PayoutFile file) {}

  /** After a payout file was written to its directory. */
  default void fileWritten(PayoutFile file) {}
}
