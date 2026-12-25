package com.ledgerline.webhooks.domain;

import java.nio.charset.StandardCharsets;
import java.security.InvalidKeyException;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.List;
import java.util.Objects;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;

/**
 * The {@code Ledgerline-Signature} header: {@code t=<unix seconds>,v1=<hex>[,v1=<hex>...]}, where
 * each {@code v1} is HMAC-SHA256 under one signing secret of {@code t + "." + body}. During a
 * secret rotation the header carries one {@code v1} per secret still in use, so a receiver holding
 * either the old or the new secret can verify it.
 */
public final class WebhookSignature {

  public static final String HEADER = "Ledgerline-Signature";
  private static final String ALGORITHM = "HmacSHA256";
  private static final HexFormat HEX = HexFormat.of();

  private WebhookSignature() {}

  /** The header value for {@code body} sent at {@code timestamp}, signed with every secret. */
  public static String header(Instant timestamp, byte[] body, List<byte[]> secrets) {
    if (secrets.isEmpty()) {
      throw new IllegalArgumentException("a webhook is never sent unsigned");
    }
    long t = timestamp.getEpochSecond();
    StringBuilder header = new StringBuilder("t=").append(t);
    for (byte[] secret : secrets) {
      header.append(",v1=").append(HEX.formatHex(hmac(secret, signedContent(t, body))));
    }
    return header.toString();
  }

  /**
   * Verifies a header as a receiver should: the timestamp is within {@code tolerance} of {@code
   * now}, and at least one {@code v1} signature matches {@code secret}, compared in constant time.
   */
  public static boolean verify(
      String header, byte[] body, byte[] secret, Instant now, Duration tolerance) {
    Objects.requireNonNull(secret, "secret");
    Parsed parsed = parse(header);
    if (parsed == null) {
      return false;
    }
    if (Math.abs(now.getEpochSecond() - parsed.timestamp()) > tolerance.toSeconds()) {
      return false;
    }
    byte[] expected = hmac(secret, signedContent(parsed.timestamp(), body));
    boolean match = false;
    for (byte[] candidate : parsed.signatures()) {
      match |= MessageDigest.isEqual(expected, candidate);
    }
    return match;
  }

  private record Parsed(long timestamp, List<byte[]> signatures) {}

  private static Parsed parse(String header) {
    if (header == null || header.length() > 4096) {
      return null;
    }
    Long timestamp = null;
    List<byte[]> signatures = new ArrayList<>();
    for (String part : header.split(",")) {
      int eq = part.indexOf('=');
      if (eq < 1) {
        return null;
      }
      String key = part.substring(0, eq).trim();
      String value = part.substring(eq + 1).trim();
      try {
        if (key.equals("t")) {
          if (timestamp != null) {
            return null;
          }
          timestamp = Long.parseLong(value);
        } else if (key.equals("v1")) {
          if (value.length() != 64) {
            return null;
          }
          signatures.add(HEX.parseHex(value));
        }
      } catch (IllegalArgumentException e) {
        return null;
      }
    }
    if (timestamp == null || signatures.isEmpty()) {
      return null;
    }
    return new Parsed(timestamp, signatures);
  }

  private static byte[] signedContent(long timestamp, byte[] body) {
    byte[] prefix = (timestamp + ".").getBytes(StandardCharsets.US_ASCII);
    byte[] content = new byte[prefix.length + body.length];
    System.arraycopy(prefix, 0, content, 0, prefix.length);
    System.arraycopy(body, 0, content, prefix.length, body.length);
    return content;
  }

  private static byte[] hmac(byte[] secret, byte[] content) {
    try {
      Mac mac = Mac.getInstance(ALGORITHM);
      mac.init(new SecretKeySpec(secret, ALGORITHM));
      return mac.doFinal(content);
    } catch (NoSuchAlgorithmException | InvalidKeyException e) {
      throw new IllegalStateException("HMAC-SHA256 is unavailable", e);
    }
  }
}
