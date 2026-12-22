package com.ledgerline.ledger.application;

import java.util.Objects;

/** An HTTP response status and exact body, as recorded for an idempotency key. */
public record StoredResponse(int status, String body) {

  public StoredResponse {
    Objects.requireNonNull(body, "body");
    if (status < 200 || status > 299) {
      throw new IllegalArgumentException("Only successful responses are recorded: " + status);
    }
  }
}
