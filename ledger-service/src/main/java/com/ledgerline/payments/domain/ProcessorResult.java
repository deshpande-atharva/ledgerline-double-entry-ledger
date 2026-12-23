package com.ledgerline.payments.domain;

import java.util.Objects;
import java.util.Optional;

/**
 * The classified result of one processor request. {@code reference} is the processor's reference
 * for the operation (for an authorization, the reference later captures and cancels quote).
 */
public record ProcessorResult(
    AttemptOutcome outcome,
    Optional<Integer> httpStatus,
    Optional<String> errorClass,
    Optional<String> reference,
    Optional<String> declineCode,
    long latencyMillis) {

  public ProcessorResult {
    Objects.requireNonNull(outcome, "outcome");
    if (outcome == AttemptOutcome.PENDING) {
      throw new IllegalArgumentException("a result is never pending");
    }
  }

  public static ProcessorResult of(AttemptOutcome outcome, Integer httpStatus, String errorClass) {
    return new ProcessorResult(
        outcome,
        Optional.ofNullable(httpStatus),
        Optional.ofNullable(errorClass),
        Optional.empty(),
        Optional.empty(),
        0);
  }

  public ProcessorResult withLatency(long millis) {
    return new ProcessorResult(outcome, httpStatus, errorClass, reference, declineCode, millis);
  }
}
