package com.ledgerline.payments.application;

import com.ledgerline.payments.domain.AttemptId;
import com.ledgerline.payments.domain.ProcessorResult;

/**
 * Called after a processor answered and before its outcome is recorded. The default does nothing; a
 * replacement bean can interrupt the protocol at that point to exercise crash recovery.
 */
public interface ProcessorCallObserver {

  ProcessorCallObserver NONE = (attempt, result) -> {};

  void beforeOutcomeRecorded(AttemptId attempt, ProcessorResult result);
}
