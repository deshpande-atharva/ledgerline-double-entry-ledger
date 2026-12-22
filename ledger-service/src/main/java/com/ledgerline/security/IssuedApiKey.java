package com.ledgerline.security;

import java.util.UUID;

/** A newly created key. The token is available only at creation and is never stored. */
public record IssuedApiKey(UUID keyId, String token) {

  @Override
  public String toString() {
    return "IssuedApiKey[keyId=" + keyId + ", token=<redacted>]";
  }
}
