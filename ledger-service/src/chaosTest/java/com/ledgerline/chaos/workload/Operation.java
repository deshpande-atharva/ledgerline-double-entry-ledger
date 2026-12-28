package com.ledgerline.chaos.workload;

import com.ledgerline.chaos.api.HttpJson.Response;
import com.ledgerline.chaos.api.LedgerlineClient;
import java.time.Duration;

/**
 * One logical client operation: a request and the idempotency key it is always sent with. A client
 * that receives no definite answer sends the same request with the same key again, as a real API
 * client would after a timeout or a connection reset.
 */
public final class Operation {

  private final String kind;
  private final String method;
  private final String path;
  private final Object body;
  private final String idempotencyKey;
  private Response last;
  private int attempts;

  public Operation(String kind, String method, String path, Object body, String idempotencyKey) {
    this.kind = kind;
    this.method = method;
    this.path = path;
    this.body = body;
    this.idempotencyKey = idempotencyKey;
  }

  /**
   * Sends the request until it gets a definite answer, at most {@code tries} times.
   *
   * @return whether the outcome is now definite
   */
  public synchronized boolean execute(LedgerlineClient client, int tries, Duration pause) {
    for (int i = 0; i < tries && !definite(); i++) {
      if (i > 0) {
        sleep(pause);
      }
      attempts++;
      last = client.send(method, path, body, idempotencyKey);
    }
    return definite();
  }

  /**
   * Whether the client knows the outcome: any 2xx or 4xx except a key still in use by a concurrent
   * request, and 503 NO_PROCESSOR_AVAILABLE, which records the payment as failed.
   */
  public synchronized boolean definite() {
    if (last == null) {
      return false;
    }
    int s = last.status();
    if (s == 409 && "IDEMPOTENCY_KEY_IN_USE".equals(last.path("code").asString(""))) {
      return false;
    }
    if (s == 503 && "NO_PROCESSOR_AVAILABLE".equals(last.path("code").asString(""))) {
      return true;
    }
    return s >= 200 && s < 500;
  }

  public synchronized boolean succeeded() {
    return last != null && last.ok();
  }

  public synchronized Response last() {
    return last;
  }

  public synchronized int attempts() {
    return attempts;
  }

  public String kind() {
    return kind;
  }

  public String idempotencyKey() {
    return idempotencyKey;
  }

  @Override
  public synchronized String toString() {
    return kind
        + " "
        + method
        + " "
        + path
        + " key="
        + idempotencyKey
        + " attempts="
        + attempts
        + " last="
        + (last == null
            ? "none"
            : last.status() + (last.error() != null ? " " + last.error() : ""));
  }

  private static void sleep(Duration d) {
    try {
      Thread.sleep(d.toMillis());
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new IllegalStateException(e);
    }
  }
}
