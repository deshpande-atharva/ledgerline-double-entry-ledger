package com.ledgerline.payments.application;

/** The client operations an idempotency key can be bound to. */
public enum PaymentOperationType {
  CREATE_PAYMENT,
  CAPTURE_PAYMENT,
  CANCEL_PAYMENT,
  REFUND_PAYMENT
}
