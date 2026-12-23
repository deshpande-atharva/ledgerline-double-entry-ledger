package com.ledgerline.payments.domain;

/**
 * The outcome of a request to a processor.
 *
 * <ul>
 *   <li>{@link #SUCCEEDED} and {@link #DECLINED}: definite answers.
 *   <li>{@link #FAILED_NOT_SENT}: the request provably never reached the processor (connection
 *       refused, unresolvable host, connect timeout, open circuit); safe to treat as not applied.
 *   <li>{@link #FAILED_DEFINITE}: the processor rejected the request without effect (a 4xx).
 *   <li>{@link #UNKNOWN}: the processor may have acted (read timeout, connection reset after
 *       sending, 5xx, malformed answer).
 *   <li>{@link #NOT_FOUND}: an inquiry found no record of the operation.
 * </ul>
 */
public enum AttemptOutcome {
  PENDING,
  SUCCEEDED,
  DECLINED,
  FAILED_NOT_SENT,
  FAILED_DEFINITE,
  UNKNOWN,
  NOT_FOUND;

  /** True if the processor certainly did not apply the operation. */
  public boolean definitelyNotApplied() {
    return this == DECLINED || this == FAILED_NOT_SENT || this == FAILED_DEFINITE;
  }

  /** True if the processor recorded a result under the request's idempotency key. */
  public boolean recordedByProcessor() {
    return this == SUCCEEDED || this == DECLINED || this == FAILED_DEFINITE;
  }
}
