package com.ledgerline.activity;

/** A projection operation that cannot run in the projection's current state. */
public class ProjectionException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  private final String code;

  public ProjectionException(String code, String message) {
    super(message);
    this.code = code;
  }

  public String code() {
    return code;
  }
}
