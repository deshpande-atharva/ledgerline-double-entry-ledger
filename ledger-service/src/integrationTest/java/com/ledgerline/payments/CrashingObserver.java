package com.ledgerline.payments;

import com.ledgerline.payments.application.ProcessorCallObserver;
import com.ledgerline.payments.domain.AttemptId;
import com.ledgerline.payments.domain.ProcessorResult;
import java.util.concurrent.atomic.AtomicInteger;

/**
 * Interrupts the protocol after the processor answered and before the answer is recorded, as a
 * process crash at that point would, for the next {@code n} processor calls.
 */
final class CrashingObserver implements ProcessorCallObserver {

  private final AtomicInteger remaining = new AtomicInteger();
  private final AtomicInteger crashes = new AtomicInteger();

  void crashNext(int n) {
    remaining.set(n);
  }

  int crashes() {
    return crashes.get();
  }

  @Override
  public void beforeOutcomeRecorded(AttemptId attempt, ProcessorResult result) {
    if (remaining.getAndUpdate(n -> Math.max(0, n - 1)) > 0) {
      crashes.incrementAndGet();
      throw new IllegalStateException("simulated crash before recording " + attempt);
    }
  }
}
