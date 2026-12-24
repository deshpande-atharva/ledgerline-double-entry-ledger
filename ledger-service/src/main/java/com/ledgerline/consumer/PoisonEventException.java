package com.ledgerline.consumer;

/**
 * A record that cannot be read as an event; it is sent to the dead-letter topic without retries.
 */
public class PoisonEventException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  public PoisonEventException(String message, Throwable cause) {
    super(message, cause);
  }
}
