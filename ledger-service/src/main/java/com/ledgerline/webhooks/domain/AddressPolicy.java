package com.ledgerline.webhooks.domain;

import java.net.Inet4Address;
import java.net.Inet6Address;
import java.net.InetAddress;
import java.util.Optional;

/**
 * Which network addresses a webhook may be sent to. Addresses inside the service's own network or
 * otherwise not publicly routable are refused, so a registered URL cannot reach internal systems or
 * cloud metadata services.
 */
public final class AddressPolicy {

  private AddressPolicy() {}

  /** Why an address is refused. */
  public enum Blocked {
    UNSPECIFIED,
    LOOPBACK,
    PRIVATE,
    LINK_LOCAL,
    CGNAT,
    MULTICAST,
    RESERVED
  }

  /** The reason {@code address} is refused, or empty if a webhook may be sent to it. */
  public static Optional<Blocked> check(InetAddress address) {
    byte[] b = address.getAddress();
    if (address instanceof Inet4Address) {
      return checkV4(b);
    }
    if (address instanceof Inet6Address) {
      return checkV6(b);
    }
    return Optional.of(Blocked.RESERVED);
  }

  private static Optional<Blocked> checkV4(byte[] b) {
    int a0 = b[0] & 0xff;
    int a1 = b[1] & 0xff;
    int a2 = b[2] & 0xff;
    if (a0 == 0) {
      return Optional.of(Blocked.UNSPECIFIED);
    }
    if (a0 == 127) {
      return Optional.of(Blocked.LOOPBACK);
    }
    if (a0 == 10 || (a0 == 172 && a1 >= 16 && a1 <= 31) || (a0 == 192 && a1 == 168)) {
      return Optional.of(Blocked.PRIVATE);
    }
    if (a0 == 169 && a1 == 254) {
      return Optional.of(Blocked.LINK_LOCAL);
    }
    if (a0 == 100 && a1 >= 64 && a1 <= 127) {
      return Optional.of(Blocked.CGNAT);
    }
    if (a0 >= 224 && a0 <= 239) {
      return Optional.of(Blocked.MULTICAST);
    }
    if (a0 >= 240
        || (a0 == 192 && a1 == 0 && a2 == 0)
        || (a0 == 192 && a1 == 0 && a2 == 2)
        || (a0 == 198 && (a1 == 18 || a1 == 19))
        || (a0 == 198 && a1 == 51 && a2 == 100)
        || (a0 == 203 && a1 == 0 && a2 == 113)) {
      return Optional.of(Blocked.RESERVED);
    }
    return Optional.empty();
  }

  private static Optional<Blocked> checkV6(byte[] b) {
    boolean allZeroButLast = true;
    for (int i = 0; i < 15; i++) {
      if (b[i] != 0) {
        allZeroButLast = false;
        break;
      }
    }
    if (allZeroButLast && b[15] == 0) {
      return Optional.of(Blocked.UNSPECIFIED);
    }
    if (allZeroButLast && b[15] == 1) {
      return Optional.of(Blocked.LOOPBACK);
    }
    if (embedsV4(b)) {
      byte[] v4 = {b[12], b[13], b[14], b[15]};
      return checkV4(v4);
    }
    int first = b[0] & 0xff;
    int second = b[1] & 0xff;
    if ((first & 0xfe) == 0xfc) {
      return Optional.of(Blocked.PRIVATE);
    }
    if (first == 0xfe && (second & 0xc0) == 0x80) {
      return Optional.of(Blocked.LINK_LOCAL);
    }
    if (first == 0xfe && (second & 0xc0) == 0xc0) {
      return Optional.of(Blocked.PRIVATE);
    }
    if (first == 0xff) {
      return Optional.of(Blocked.MULTICAST);
    }
    if (first == 0x20 && second == 0x01 && (b[2] & 0xff) == 0x0d && (b[3] & 0xff) == 0xb8) {
      return Optional.of(Blocked.RESERVED);
    }
    if ((first & 0xe0) != 0x20) {
      return Optional.of(Blocked.RESERVED);
    }
    return Optional.empty();
  }

  /**
   * IPv4-mapped ({@code ::ffff:a.b.c.d}), IPv4-compatible ({@code ::a.b.c.d}) and NAT64 ({@code
   * 64:ff9b::a.b.c.d}) addresses carry an IPv4 address that a connection may end up reaching.
   */
  private static boolean embedsV4(byte[] b) {
    boolean zeroPrefix = true;
    for (int i = 0; i < 10; i++) {
      zeroPrefix &= b[i] == 0;
    }
    if (zeroPrefix
        && ((b[10] == (byte) 0xff && b[11] == (byte) 0xff) || (b[10] == 0 && b[11] == 0))) {
      return true;
    }
    boolean nat64 = b[0] == 0 && b[1] == 0x64 && b[2] == (byte) 0xff && b[3] == (byte) 0x9b;
    for (int i = 4; i < 12 && nat64; i++) {
      nat64 = b[i] == 0;
    }
    return nat64;
  }
}
