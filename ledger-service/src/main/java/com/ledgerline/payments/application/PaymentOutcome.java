package com.ledgerline.payments.application;

/**
 * The result of a payment operation request: the payment as it stands after the request, and
 * whether the request was a replay of an earlier one with the same idempotency key.
 */
public record PaymentOutcome(PaymentView view, boolean replayed) {}
