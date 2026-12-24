package com.ledgerline.payments.application;

import java.time.Duration;
import java.util.Map;
import java.util.Optional;

/**
 * Processor callback settings.
 *
 * @param secrets shared signing secret per secret reference (the name a processor integration gives
 *     in {@code callback_secret_ref}), from configuration or the environment only; never stored in
 *     the database or committed
 * @param allowedSkew how far a callback's timestamp may lie from the current time
 * @param retryDelay wait before processing a stored callback again after a failure, or before
 *     looking again for the request an unmatched callback names
 * @param unmatchedWindow how long an unmatched callback keeps being retried before it is left for
 *     review
 */
public record CallbackSettings(
    Map<String, String> secrets,
    Duration allowedSkew,
    Duration retryDelay,
    Duration unmatchedWindow) {

  public CallbackSettings {
    secrets = Map.copyOf(secrets);
    for (Duration d : new Duration[] {allowedSkew, retryDelay, unmatchedWindow}) {
      if (d == null || d.isNegative() || d.isZero()) {
        throw new IllegalArgumentException("callback timings must be positive");
      }
    }
    secrets.forEach((code, secret) -> {
      if (secret == null || secret.length() < 16) {
        throw new IllegalArgumentException(
            "the callback secret " + code + " must have at least 16 characters");
      }
    });
  }

  public Optional<String> secret(String secretRef) {
    return Optional.ofNullable(secrets.get(secretRef));
  }

  @Override
  public String toString() {
    return "CallbackSettings[secretRefs="
        + secrets.keySet()
        + ", allowedSkew="
        + allowedSkew
        + ", retryDelay="
        + retryDelay
        + ", unmatchedWindow="
        + unmatchedWindow
        + "]";
  }
}
