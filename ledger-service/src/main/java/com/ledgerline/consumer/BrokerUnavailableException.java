package com.ledgerline.consumer;

/** The event broker could not be reached, or did not acknowledge a record in time. */
public class BrokerUnavailableException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  BrokerUnavailableException(String message, Throwable cause) {
    super(message, cause);
  }
}
