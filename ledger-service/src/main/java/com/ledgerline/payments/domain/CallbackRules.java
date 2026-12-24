package com.ledgerline.payments.domain;

import java.util.Optional;
import java.util.OptionalLong;

/**
 * How a callback relates to what is already recorded. A callback is evidence, never an order: it
 * resolves an operation only while that operation, under that key, is still awaiting its outcome;
 * otherwise it is compared with the definite outcome on record.
 *
 * <p>Outcomes are compared by effect: SUCCEEDED (applied) against DECLINED or FAILED_DEFINITE (not
 * applied). A disagreement on effect is a CONFLICT, kept for review and never applied, because
 * applying it would move money or a payment state backwards on contradictory evidence. Reporting an
 * effect for an operation recorded with no definite outcome at all is also a CONFLICT: the
 * operation was given up as not applied (for example an authorization failed after the processor
 * had no record), and only review can settle it.
 */
public final class CallbackRules {

  /** What to do with a callback. */
  public enum Verdict {
    APPLY,
    NO_OP,
    CONFLICT
  }

  private CallbackRules() {}

  /**
   * @param awaiting whether the operation under the callback's key is still awaiting its outcome
   *     (in flight or unknown, and the key is the one last sent for it)
   * @param recorded the definite outcome recorded under the key, if any
   * @param expectedAmount the amount sent under the key, if the operation has one
   */
  public static Verdict verdict(
      boolean awaiting,
      Optional<AttemptOutcome> recorded,
      ProcessorCallback callback,
      OptionalLong expectedAmount) {
    if (callback.outcome() == AttemptOutcome.SUCCEEDED
        && callback.amountMinor().isPresent()
        && expectedAmount.isPresent()
        && callback.amountMinor().getAsLong() != expectedAmount.getAsLong()) {
      return Verdict.CONFLICT;
    }
    if (awaiting) {
      return Verdict.APPLY;
    }
    boolean applied = callback.outcome() == AttemptOutcome.SUCCEEDED;
    if (recorded.isEmpty()) {
      return applied ? Verdict.CONFLICT : Verdict.NO_OP;
    }
    boolean recordedApplied = recorded.get() == AttemptOutcome.SUCCEEDED;
    return applied == recordedApplied ? Verdict.NO_OP : Verdict.CONFLICT;
  }

  /** The definite outcome a refund's status records, if it has one. */
  public static Optional<AttemptOutcome> recorded(RefundStatus status) {
    return switch (status) {
      case SUCCEEDED -> Optional.of(AttemptOutcome.SUCCEEDED);
      case FAILED -> Optional.of(AttemptOutcome.FAILED_DEFINITE);
      case PROCESSING, UNKNOWN -> Optional.empty();
    };
  }
}
