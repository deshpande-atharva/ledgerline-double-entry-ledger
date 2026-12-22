package com.ledgerline.security;

import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.security.SecureRandom;
import java.util.Base64;
import java.util.HexFormat;
import java.util.Optional;
import java.util.UUID;
import java.util.regex.Matcher;
import java.util.regex.Pattern;

/**
 * Token format {@code ll_<keyId>_<secret>}: the key id is 32 lowercase hex digits, the secret 32
 * random bytes encoded as unpadded base64url (43 characters). Only SHA-256 of the secret is stored.
 * A fast hash suffices because the secret has 256 bits of entropy and cannot be guessed, unlike a
 * password.
 */
public final class ApiKeyTokens {

  static final int SECRET_BYTES = 32;

  private static final Pattern FORMAT = Pattern.compile("ll_([0-9a-f]{32})_([A-Za-z0-9_-]{43})");
  private static final SecureRandom RANDOM = new SecureRandom();
  private static final Base64.Encoder ENCODER = Base64.getUrlEncoder().withoutPadding();

  private ApiKeyTokens() {}

  /** A parsed token. {@link #toString()} never reveals the secret. */
  public record ParsedToken(UUID keyId, String secret) {

    @Override
    public String toString() {
      return "ParsedToken[keyId=" + keyId + ", secret=<redacted>]";
    }
  }

  public static String newSecret() {
    byte[] bytes = new byte[SECRET_BYTES];
    RANDOM.nextBytes(bytes);
    return ENCODER.encodeToString(bytes);
  }

  public static String format(UUID keyId, String secret) {
    return "ll_" + keyId.toString().replace("-", "") + "_" + secret;
  }

  public static Optional<ParsedToken> parse(String token) {
    if (token == null) {
      return Optional.empty();
    }
    Matcher m = FORMAT.matcher(token);
    if (!m.matches()) {
      return Optional.empty();
    }
    String hex = m.group(1);
    UUID keyId =
        new UUID(
            HexFormat.fromHexDigitsToLong(hex.substring(0, 16)),
            HexFormat.fromHexDigitsToLong(hex.substring(16)));
    return Optional.of(new ParsedToken(keyId, m.group(2)));
  }

  public static byte[] hash(String secret) {
    try {
      return MessageDigest.getInstance("SHA-256")
          .digest(secret.getBytes(StandardCharsets.US_ASCII));
    } catch (NoSuchAlgorithmException e) {
      throw new IllegalStateException("SHA-256 is not available", e);
    }
  }
}
