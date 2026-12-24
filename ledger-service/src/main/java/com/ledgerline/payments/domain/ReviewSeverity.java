package com.ledgerline.payments.domain;

/**
 * How urgently a review item needs a person. Review items flag conditions the system cannot settle
 * by itself; they are never invariant violations, which stay reserved for rules the system
 * guarantees.
 *
 * <ul>
 *   <li>{@code CRITICAL}: a processor contradicts a recorded definite outcome; money may have moved
 *       differently from what the ledger says.
 *   <li>{@code HIGH}: a failed authorization's fence is unconfirmed past its threshold, or a
 *       callback stayed unmatched past its retry window; a processor may hold funds or know of an
 *       operation the ledger does not.
 *   <li>{@code MEDIUM}: a callback is still unprocessed past its threshold, or a payment is still
 *       in flight past the recovery threshold; automatic handling is late.
 * </ul>
 */
public enum ReviewSeverity {
  CRITICAL,
  HIGH,
  MEDIUM;

  public static final String CALLBACK_NEEDS_REVIEW = "callback_needs_review";
  public static final String FENCE_NOT_CONFIRMED = "fence_not_confirmed";
  public static final String PAYMENT_IN_FLIGHT_OVERDUE = "payment_in_flight_overdue";

  /** The severity of a review item, from its check and, for callbacks, the callback status. */
  public static ReviewSeverity of(String check, String reason) {
    return switch (check) {
      case CALLBACK_NEEDS_REVIEW ->
          switch (reason == null ? "" : reason) {
            case "CONFLICT" -> CRITICAL;
            case "UNMATCHED" -> HIGH;
            default -> MEDIUM;
          };
      case FENCE_NOT_CONFIRMED -> HIGH;
      default -> MEDIUM;
    };
  }
}
