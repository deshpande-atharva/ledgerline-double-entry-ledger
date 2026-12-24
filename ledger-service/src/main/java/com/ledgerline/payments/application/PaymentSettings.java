package com.ledgerline.payments.application;

import java.time.Duration;

/**
 * Timing of payment processing.
 *
 * @param connectTimeout bound on establishing a processor connection
 * @param readTimeout bound on waiting for a processor's answer once the request is sent
 * @param recoveryMargin added to the request timeouts before a pending attempt is presumed
 *     interrupted
 * @param settleWindow time after sending during which a processor with no record of a request may
 *     still be processing it
 * @param resolutionDelay base wait before the next attempt to resolve an unknown outcome; doubled
 *     after each attempt, with jitter
 * @param resolutionMaxDelay upper bound of that wait
 * @param resolutionLease how long a resolver owns a payment it is resolving
 * @param idempotencyLockTimeout bound on waiting for a concurrent request holding the same key
 * @param walletHoldExpiry lifetime of the hold that authorizes a wallet payment
 * @param cardAuthorizationValidity how long a processor keeps a card authorization capturable,
 *     counted from the first request of the authorization
 */
public record PaymentSettings(
    Duration connectTimeout,
    Duration readTimeout,
    Duration recoveryMargin,
    Duration settleWindow,
    Duration resolutionDelay,
    Duration resolutionMaxDelay,
    Duration resolutionLease,
    Duration idempotencyLockTimeout,
    Duration walletHoldExpiry,
    Duration cardAuthorizationValidity) {

  public PaymentSettings {
    for (Duration d :
        new Duration[] {
          connectTimeout,
          readTimeout,
          recoveryMargin,
          settleWindow,
          resolutionDelay,
          resolutionMaxDelay,
          resolutionLease,
          idempotencyLockTimeout,
          walletHoldExpiry,
          cardAuthorizationValidity
        }) {
      if (d == null || d.isNegative() || d.isZero()) {
        throw new IllegalArgumentException("payment timings must be positive");
      }
    }
    if (resolutionMaxDelay.compareTo(resolutionDelay) < 0) {
      throw new IllegalArgumentException("resolver max-delay must not be below retry-delay");
    }
  }

  /** How long after sending a still-pending attempt is presumed interrupted. */
  public Duration interruptedAfter() {
    return connectTimeout.plus(readTimeout).plus(recoveryMargin);
  }
}
