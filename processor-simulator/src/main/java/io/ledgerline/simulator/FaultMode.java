package io.ledgerline.simulator;

/**
 * How the simulator treats one request. The "after" modes process the request and record its result
 * before misbehaving, so the processor has acted although the client cannot tell.
 */
public enum FaultMode {
  /** Process and answer normally. */
  NONE,
  /** Decline the authorization (do not honor). */
  DECLINE,
  /** Decline the authorization for insufficient funds. */
  INSUFFICIENT_FUNDS,
  /** Reject the request with 422 without acting on it; the rejection is recorded. */
  REJECT,
  /** Answer 500 without processing or recording anything. */
  ERROR_BEFORE,
  /** Process and record, then answer 500. */
  ERROR_AFTER,
  /** Process and record, then answer only after the configured delay, past the client's timeout. */
  TIMEOUT_AFTER,
  /** Process and record, then close the connection without answering. */
  DROP_AFTER,
  /** Process and record, then answer 200 with a body that is not valid JSON. */
  MALFORMED_AFTER,
  /**
   * Hold the request in transit for the configured late-arrival delay before processing it, as a
   * request delayed in the network would be; then process and answer normally.
   */
  LATE_ARRIVAL;

  boolean processes() {
    return this != ERROR_BEFORE;
  }
}
