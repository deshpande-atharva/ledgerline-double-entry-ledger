package com.ledgerline.webhooks.domain;

import java.util.Objects;

/** A rejected webhook administration request. */
public class WebhookException extends RuntimeException {

  private static final long serialVersionUID = 1L;

  private final WebhookErrorCode code;

  public WebhookException(WebhookErrorCode code, String message) {
    super(message);
    this.code = Objects.requireNonNull(code, "code");
  }

  public WebhookErrorCode code() {
    return code;
  }
}
