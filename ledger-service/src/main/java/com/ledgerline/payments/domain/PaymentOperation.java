package com.ledgerline.payments.domain;

/** The operations performed on a payment, each with its in-flight and unknown status. */
public enum PaymentOperation {
  AUTHORIZE(PaymentStatus.AUTHORIZING, PaymentStatus.AUTH_UNKNOWN),
  CAPTURE(PaymentStatus.CAPTURING, PaymentStatus.CAPTURE_UNKNOWN),
  CANCEL(PaymentStatus.CANCELING, PaymentStatus.CANCEL_UNKNOWN);

  private final PaymentStatus inFlight;
  private final PaymentStatus unknown;

  PaymentOperation(PaymentStatus inFlight, PaymentStatus unknown) {
    this.inFlight = inFlight;
    this.unknown = unknown;
  }

  public PaymentStatus inFlight() {
    return inFlight;
  }

  public PaymentStatus unknown() {
    return unknown;
  }

  /** The operation whose outcome is pending or unknown in {@code status}, if any. */
  public static java.util.Optional<PaymentOperation> pendingIn(PaymentStatus status) {
    for (PaymentOperation op : values()) {
      if (op.inFlight == status || op.unknown == status) {
        return java.util.Optional.of(op);
      }
    }
    return java.util.Optional.empty();
  }
}
