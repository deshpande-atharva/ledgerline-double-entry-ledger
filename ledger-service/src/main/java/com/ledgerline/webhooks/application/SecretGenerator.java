package com.ledgerline.webhooks.application;

import java.security.SecureRandom;
import java.util.Base64;

/** New signing secrets: {@code whsec_} followed by 32 random bytes, base64url without padding. */
public final class SecretGenerator {

  public static final String PREFIX = "whsec_";
  private static final SecureRandom RANDOM = new SecureRandom();

  private SecretGenerator() {}

  public static String generate() {
    byte[] bytes = new byte[32];
    RANDOM.nextBytes(bytes);
    return PREFIX + Base64.getUrlEncoder().withoutPadding().encodeToString(bytes);
  }
}
