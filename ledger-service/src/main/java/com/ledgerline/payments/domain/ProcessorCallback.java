package com.ledgerline.payments.domain;

import java.time.Instant;
import java.util.Objects;
import java.util.Optional;
import java.util.OptionalLong;

/**
 * A processor's report of an operation's outcome: which operation, under which idempotency key, and
 * how it ended. {@code outcome} is SUCCEEDED, DECLINED or FAILED_DEFINITE.
 */
public record ProcessorCallback(
    String eventId,
    PaymentOperation operation,
    String idempotencyKey,
    AttemptOutcome outcome,
    Optional<String> reference,
    OptionalLong amountMinor,
    Instant occurredAt) {

  public ProcessorCallback {
    Objects.requireNonNull(eventId, "eventId");
    Objects.requireNonNull(operation, "operation");
    Objects.requireNonNull(idempotencyKey, "idempotencyKey");
    Objects.requireNonNull(occurredAt, "occurredAt");
    if (outcome != AttemptOutcome.SUCCEEDED
        && outcome != AttemptOutcome.DECLINED
        && outcome != AttemptOutcome.FAILED_DEFINITE) {
      throw new IllegalArgumentException("a callback reports a definite outcome, not " + outcome);
    }
    if (operation == PaymentOperation.FENCE) {
      throw new IllegalArgumentException("fences are not reported by callback");
    }
  }

  /** The callback's outcome as the result of a processor request. */
  public ProcessorResult asResult() {
    return new ProcessorResult(
        outcome, Optional.empty(), Optional.of("CALLBACK"), reference, Optional.empty(), 0);
  }
}
