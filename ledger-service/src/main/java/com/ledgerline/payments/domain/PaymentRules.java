package com.ledgerline.payments.domain;

import java.time.Duration;
import java.time.Instant;
import java.util.List;

/** Payment rules: transitions after a processor outcome, preconditions, processor keys. */
public final class PaymentRules {

  private PaymentRules() {}

  /**
   * The status a definite or unknown outcome of {@code operation} leads to. NOT_FOUND is not an
   * outcome of an operation; resolving it is a policy decision (see {@link #afterNoRecord}).
   */
  public static PaymentStatus after(PaymentOperation operation, AttemptOutcome outcome) {
    return switch (outcome) {
      case SUCCEEDED ->
          switch (operation) {
            case AUTHORIZE -> PaymentStatus.AUTHORIZED;
            case CAPTURE -> PaymentStatus.CAPTURED;
            case CANCEL -> PaymentStatus.CANCELED;
            case FENCE -> throw new IllegalArgumentException("a fence leaves the status unchanged");
          };
      case DECLINED ->
          operation == PaymentOperation.AUTHORIZE
              ? PaymentStatus.DECLINED
              : PaymentStatus.AUTHORIZED;
      case FAILED_NOT_SENT, FAILED_DEFINITE ->
          operation == PaymentOperation.AUTHORIZE ? PaymentStatus.FAILED : PaymentStatus.AUTHORIZED;
      case UNKNOWN -> operation.unknown();
      case PENDING, NOT_FOUND ->
          throw new IllegalArgumentException(outcome + " does not decide a payment's status");
    };
  }

  /**
   * The fence state after a fence's outcome: confirmed, definitively refused, or still pending (the
   * processor may not have received it, so it is sent again).
   */
  public static FenceState afterFence(AttemptOutcome outcome) {
    return switch (outcome) {
      case SUCCEEDED -> FenceState.DONE;
      case DECLINED, FAILED_DEFINITE -> FenceState.REJECTED;
      case UNKNOWN, FAILED_NOT_SENT -> FenceState.PENDING;
      case PENDING, NOT_FOUND ->
          throw new IllegalArgumentException(outcome + " is not an outcome of a fence");
    };
  }

  /** What an inquiry that found no record of the operation means. */
  public enum NoRecordAction {
    /** Too early to conclude: the request may still be in transit or processing. */
    WAIT,
    /** The authorization never happened: the payment fails. */
    FAIL,
    /** Re-send the capture or cancel with the same processor key; the processor deduplicates. */
    RETRY_SAME_KEY
  }

  /**
   * After the settle window has passed since the request was sent, a missing record means the
   * request never took effect. An authorization is then failed rather than re-sent, so a customer
   * who has already gone is never authorized late, and fenced, so a copy still in transit is never
   * applied; a capture or cancel is re-sent with the same key, which the processor applies at most
   * once.
   */
  public static NoRecordAction afterNoRecord(
      PaymentOperation operation, Instant sentAt, Instant now, Duration settleWindow) {
    if (sentAt.plus(settleWindow).isAfter(now)) {
      return NoRecordAction.WAIT;
    }
    return operation == PaymentOperation.AUTHORIZE
        ? NoRecordAction.FAIL
        : NoRecordAction.RETRY_SAME_KEY;
  }

  /**
   * The wait before the next resolution attempt after {@code attempts} earlier ones: the base delay
   * doubled per attempt, capped at {@code max}, then scaled by {@code jitter} in [0, 1) into the
   * upper half of that range, so payments that became unknown together spread out.
   */
  public static Duration backoff(Duration base, Duration max, int attempts, double jitter) {
    if (attempts < 0 || jitter < 0 || jitter >= 1) {
      throw new IllegalArgumentException("attempts must be non-negative and jitter in [0, 1)");
    }
    long cap = max.toMillis();
    long delay = base.toMillis();
    for (int i = 0; i < attempts && delay < cap; i++) {
      delay = Math.min(cap, delay * 2);
    }
    delay = Math.min(cap, delay);
    return Duration.ofMillis(delay / 2 + (long) (jitter * (delay - delay / 2)));
  }

  /** The failure code recorded with a DECLINED or FAILED payment. */
  public static String failureCode(ProcessorResult result) {
    return switch (result.outcome()) {
      case DECLINED ->
          result
              .declineCode()
              .map(c ->
                  "DECLINED_" + c.toUpperCase(java.util.Locale.ROOT).replaceAll("[^A-Z0-9_]", "_"))
              .map(c -> c.length() > 64 ? c.substring(0, 64) : c)
              .orElse("DECLINED");
      case FAILED_NOT_SENT -> "PROCESSOR_NOT_REACHED";
      case FAILED_DEFINITE -> "PROCESSOR_REJECTED";
      default -> throw new IllegalArgumentException(result.outcome() + " is not a failure");
    };
  }

  /**
   * The processor idempotency key of an operation: deterministic per payment, operation and
   * generation, so every retry of one operation reuses it. The generation advances only after the
   * processor recorded a definite rejection under the previous key (which it would otherwise
   * replay), so a capture or cancel attempted again after such a rejection is a new operation.
   */
  public static String processorKey(
      PaymentId payment, PaymentOperation operation, List<Attempt> attempts) {
    long rejected =
        attempts.stream()
            .filter(a -> a.kind() == AttemptKind.SEND && a.operation() == operation)
            .map(Attempt::processorKey)
            .distinct()
            .filter(key ->
                attempts.stream()
                    .anyMatch(a ->
                        a.processorKey().equals(key)
                            && (a.outcome() == AttemptOutcome.DECLINED
                                || a.outcome() == AttemptOutcome.FAILED_DEFINITE)))
            .count();
    return "pay_"
        + payment
        + "_"
        + operation.name().toLowerCase(java.util.Locale.ROOT)
        + "_"
        + (rejected + 1);
  }

  /** Requires a payment to be AUTHORIZED before a capture or cancel starts. */
  public static void requireAuthorized(Payment payment) {
    PaymentStatus status = payment.status();
    if (status == PaymentStatus.AUTHORIZED) {
      return;
    }
    if (status.inFlight() || status == PaymentStatus.CREATED) {
      throw new PaymentException(
          PaymentErrorCode.PAYMENT_OPERATION_IN_PROGRESS,
          "payment " + payment.id() + " has an operation in progress (" + status + ")");
    }
    if (status.unknown()) {
      throw new PaymentException(
          PaymentErrorCode.PAYMENT_OUTCOME_UNKNOWN,
          "the outcome of the last operation on payment "
              + payment.id()
              + " is unknown ("
              + status
              + ")");
    }
    throw new PaymentException(
        PaymentErrorCode.PAYMENT_NOT_AUTHORIZED,
        "payment " + payment.id() + " is " + status + ", not AUTHORIZED");
  }

  public static void requireCapturable(Payment payment, long amountMinor) {
    requireAuthorized(payment);
    if (amountMinor <= 0) {
      throw new PaymentException(
          PaymentErrorCode.INVALID_PAYMENT, "capture amount must be positive");
    }
    if (amountMinor > payment.amountMinor()) {
      throw new PaymentException(
          PaymentErrorCode.CAPTURE_EXCEEDS_AUTHORIZED,
          "capture amount " + amountMinor + " exceeds the authorized " + payment.amountMinor());
    }
  }
}
