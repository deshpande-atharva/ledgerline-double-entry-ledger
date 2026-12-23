package io.ledgerline.simulator;

import java.time.Duration;

/**
 * What the HTTP layer does with a request: answer with a status and body, possibly after a delay,
 * or close the connection without answering.
 */
public record Reply(int status, String body, Duration delay, boolean drop) {

  static Reply of(int status, String body) {
    return new Reply(status, body, Duration.ZERO, false);
  }

  static Reply dropped() {
    return new Reply(0, "", Duration.ZERO, true);
  }

  Reply delayed(Duration by) {
    return new Reply(status, body, by, drop);
  }
}
