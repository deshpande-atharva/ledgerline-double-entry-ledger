package com.ledgerline.payments.domain;

/**
 * The operations sent to a processor for a payment. Authorize, capture and cancel each have an
 * in-flight and an unknown status. A fence (a cancel under a failed authorization's key) and a
 * refund have neither: a fence leaves the payment's status unchanged, and a refund's progress is
 * the refund's own status.
 */
public enum PaymentOperation {
  AUTHORIZE(PaymentStatus.AUTHORIZING, PaymentStatus.AUTH_UNKNOWN),
  CAPTURE(PaymentStatus.CAPTURING, PaymentStatus.CAPTURE_UNKNOWN),
  CANCEL(PaymentStatus.CANCELING, PaymentStatus.CANCEL_UNKNOWN),
  FENCE(null, null),
  REFUND(null, null);

  private final PaymentStatus inFlight;
  private final PaymentStatus unknown;

  PaymentOperation(PaymentStatus inFlight, PaymentStatus unknown) {
    this.inFlight = inFlight;
    this.unknown = unknown;
  }

  /** Whether the operation moves the payment through in-flight and unknown states. */
  public boolean changesStatus() {
    return inFlight != null;
  }

  public PaymentStatus inFlight() {
    if (inFlight == null) {
      throw new IllegalStateException(this + " has no in-flight status");
    }
    return inFlight;
  }

  public PaymentStatus unknown() {
    if (unknown == null) {
      throw new IllegalStateException(this + " has no unknown status");
    }
    return unknown;
  }

  /** The operation whose outcome is pending or unknown in {@code status}, if any. */
  public static java.util.Optional<PaymentOperation> pendingIn(PaymentStatus status) {
    for (PaymentOperation op : values()) {
      if (op.changesStatus() && (op.inFlight == status || op.unknown == status)) {
        return java.util.Optional.of(op);
      }
    }
    return java.util.Optional.empty();
  }
}
