package com.ledgerline.webhooks.domain;

import java.net.URI;
import java.net.URISyntaxException;
import java.util.Locale;
import java.util.Optional;
import java.util.Set;

/**
 * A syntactically acceptable webhook URL: absolute, {@code https} (or {@code http} for a host on
 * the explicit allowlist), with a host, no user information, no fragment, and not on a port of a
 * well-known internal service. Whether its host resolves to an allowed address is checked
 * separately, at registration and again on every send.
 */
public record WebhookUrl(URI uri, String host, int port, boolean allowlisted) {

  public static final int MAX_LENGTH = 2048;

  /**
   * Ports of services that are commonly reachable inside a network and never serve webhooks: SSH,
   * Telnet, SMTP, DNS, POP3, IMAP, LDAP, SMB, databases, caches, search, message brokers, Docker
   * and Kubernetes control ports.
   */
  public static final Set<Integer> BLOCKED_PORTS =
      Set.of(
          0, 22, 23, 25, 53, 110, 111, 135, 139, 143, 389, 445, 465, 587, 636, 993, 995, 1433, 1521,
          2049, 2375, 2376, 2379, 2380, 3306, 3389, 5432, 5672, 5984, 6379, 6443, 7000, 7001, 8500,
          9042, 9092, 9200, 9300, 10250, 10255, 11211, 15672, 27017, 50070);

  /** Why a URL is refused. */
  public enum Rejected {
    MALFORMED,
    SCHEME,
    USERINFO,
    FRAGMENT,
    PORT
  }

  /** A refused URL. */
  public static final class RejectedUrlException extends RuntimeException {

    private static final long serialVersionUID = 1L;

    private final Rejected reason;

    RejectedUrlException(Rejected reason, String message) {
      super(message);
      this.reason = reason;
    }

    public Rejected reason() {
      return reason;
    }
  }

  /**
   * Parses and checks {@code url}.
   *
   * @param httpAllowlist lower-case host names that may use plain http and are exempt from the
   *     address checks; empty outside local and test configurations
   * @throws RejectedUrlException if the URL is not acceptable
   */
  public static WebhookUrl parse(String url, Set<String> httpAllowlist) {
    if (url == null || url.isBlank() || url.length() > MAX_LENGTH) {
      throw new RejectedUrlException(
          Rejected.MALFORMED, "the URL must be 1 to " + MAX_LENGTH + " characters");
    }
    URI uri;
    try {
      uri = new URI(url);
    } catch (URISyntaxException e) {
      throw new RejectedUrlException(Rejected.MALFORMED, "the URL is not valid");
    }
    if (!uri.isAbsolute() || uri.isOpaque() || uri.getRawAuthority() == null) {
      throw new RejectedUrlException(Rejected.MALFORMED, "the URL must be absolute");
    }
    if (uri.getRawUserInfo() != null || uri.getRawAuthority().contains("@")) {
      throw new RejectedUrlException(
          Rejected.USERINFO, "the URL must not contain user information");
    }
    if (uri.getRawFragment() != null) {
      throw new RejectedUrlException(Rejected.FRAGMENT, "the URL must not contain a fragment");
    }
    String host = uri.getHost();
    if (host == null || host.isEmpty()) {
      throw new RejectedUrlException(Rejected.MALFORMED, "the URL must name a host");
    }
    host = host.toLowerCase(Locale.ROOT);
    if (host.startsWith("[") && host.endsWith("]")) {
      host = host.substring(1, host.length() - 1);
    }
    String scheme = uri.getScheme().toLowerCase(Locale.ROOT);
    boolean allowlisted = httpAllowlist.contains(host);
    if (!scheme.equals("https") && !(scheme.equals("http") && allowlisted)) {
      throw new RejectedUrlException(Rejected.SCHEME, "the URL must use https");
    }
    int port = uri.getPort() == -1 ? (scheme.equals("https") ? 443 : 80) : uri.getPort();
    if (BLOCKED_PORTS.contains(port) || port > 65535) {
      throw new RejectedUrlException(Rejected.PORT, "port " + port + " is not allowed");
    }
    return new WebhookUrl(uri, host, port, allowlisted);
  }

  /** The address check verdict for every resolved address of the host; empty if all are allowed. */
  public Optional<AddressPolicy.Blocked> check(Iterable<java.net.InetAddress> addresses) {
    if (allowlisted) {
      return Optional.empty();
    }
    for (java.net.InetAddress address : addresses) {
      Optional<AddressPolicy.Blocked> blocked = AddressPolicy.check(address);
      if (blocked.isPresent()) {
        return blocked;
      }
    }
    return Optional.empty();
  }
}
