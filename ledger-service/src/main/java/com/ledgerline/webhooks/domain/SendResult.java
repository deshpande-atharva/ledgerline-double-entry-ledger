package com.ledgerline.webhooks.domain;

import java.util.Optional;

/**
 * What one HTTP attempt produced: a status code with the first bytes of the response, or an error
 * class when no response was received.
 */
public record SendResult(
    Optional<Integer> httpStatus,
    Optional<String> errorClass,
    Optional<String> excerpt,
    long latencyMs) {

  public static SendResult response(int status, String excerpt, long latencyMs) {
    return new SendResult(
        Optional.of(status), Optional.empty(), Optional.ofNullable(excerpt), latencyMs);
  }

  public static SendResult error(String errorClass, long latencyMs) {
    return new SendResult(Optional.empty(), Optional.of(errorClass), Optional.empty(), latencyMs);
  }

  public boolean succeeded() {
    return httpStatus.map(s -> s >= 200 && s < 300).orElse(false);
  }

  public boolean gone() {
    return httpStatus.map(s -> s == 410).orElse(false);
  }

  /** A 3xx answer: redirects are never followed and count as a failed attempt. */
  public boolean redirect() {
    return httpStatus.map(s -> s >= 300 && s < 400).orElse(false);
  }
}
