package com.ledgerline.ledger.application;

import java.util.Objects;

/**
 * An HTTP response status, exact body and Location, as recorded for an idempotency key. The
 * Location is a path relative to the API root.
 */
public record StoredResponse(int status, String body, String location) {

  public StoredResponse {
    Objects.requireNonNull(body, "body");
    if (status < 200 || status > 299) {
      throw new IllegalArgumentException("Only successful responses are recorded: " + status);
    }
  }

  public StoredResponse(int status, String body) {
    this(status, body, null);
  }

  public StoredResponse withLocation(String newLocation) {
    return new StoredResponse(status, body, newLocation);
  }
}
