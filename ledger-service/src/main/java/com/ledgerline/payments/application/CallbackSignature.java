package com.ledgerline.payments.application;

import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.security.MessageDigest;
import java.time.Duration;
import java.time.Instant;
import java.util.HexFormat;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/**
 * Verifies a processor callback's signature: the hex HMAC-SHA256 of {@code timestamp + "." + body}
 * under the processor's shared secret, with the timestamp (epoch seconds) required to lie within
 * the allowed skew of the current time so that a captured delivery cannot be replayed later.
 * Signatures are compared in constant time.
 */
public final class CallbackSignature {

  /** The verdict on one delivery. */
  public enum Verdict {
    VALID,
    MALFORMED,
    STALE_TIMESTAMP,
    BAD_SIGNATURE
  }

  private CallbackSignature() {}

  public static Verdict verify(
      String secret,
      String timestamp,
      String body,
      String signature,
      Instant now,
      Duration allowedSkew) {
    if (secret == null
        || secret.isEmpty()
        || timestamp == null
        || signature == null
        || body == null
        || !timestamp.matches("[0-9]{1,12}")
        || !signature.matches("[0-9a-fA-F]{64}")) {
      return Verdict.MALFORMED;
    }
    Instant sent = Instant.ofEpochSecond(Long.parseLong(timestamp));
    if (Duration.between(sent, now).abs().compareTo(allowedSkew) > 0) {
      return Verdict.STALE_TIMESTAMP;
    }
    byte[] expected = mac(secret, timestamp, body);
    byte[] given = HexFormat.of().parseHex(signature.toLowerCase(java.util.Locale.ROOT));
    return MessageDigest.isEqual(expected, given) ? Verdict.VALID : Verdict.BAD_SIGNATURE;
  }

  /** The hex signature of a delivery, as a processor computes it. */
  public static String sign(String secret, String timestamp, String body) {
    return HexFormat.of().formatHex(mac(secret, timestamp, body));
  }

  private static byte[] mac(String secret, String timestamp, String body) {
    try {
      Mac mac = Mac.getInstance("HmacSHA256");
      mac.init(new SecretKeySpec(secret.getBytes(StandardCharsets.UTF_8), "HmacSHA256"));
      return mac.doFinal((timestamp + "." + body).getBytes(StandardCharsets.UTF_8));
    } catch (GeneralSecurityException e) {
      throw new IllegalStateException("HmacSHA256 is unavailable", e);
    }
  }
}
