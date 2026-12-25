package com.ledgerline.webhooks.http;

import com.ledgerline.webhooks.application.HostResolver;
import com.ledgerline.webhooks.application.WebhookMetrics;
import com.ledgerline.webhooks.domain.AddressPolicy;
import java.net.InetAddress;
import java.net.UnknownHostException;
import java.util.List;
import java.util.Locale;
import java.util.Optional;
import java.util.Set;
import org.apache.hc.client5.http.DnsResolver;

/**
 * The only resolver of the webhook HTTP client. It resolves a host once per connection and refuses
 * it unless every address is allowed; the client then connects to exactly these addresses, while
 * the Host header and TLS server name still come from the URL. A name that resolves to a public
 * address when the endpoint is registered and to an internal one later is therefore refused at send
 * time, and the client never performs a second lookup an attacker could answer differently.
 */
final class ValidatingDnsResolver implements DnsResolver {

  private final HostResolver resolver;
  private final Set<String> allowlist;
  private final WebhookMetrics metrics;

  ValidatingDnsResolver(HostResolver resolver, Set<String> allowlist, WebhookMetrics metrics) {
    this.resolver = resolver;
    this.allowlist = allowlist;
    this.metrics = metrics;
  }

  @Override
  public InetAddress[] resolve(String host) throws UnknownHostException {
    List<InetAddress> addresses = resolver.resolve(host);
    if (addresses.isEmpty()) {
      throw new UnknownHostException(host);
    }
    if (!allowlist.contains(unbracketed(host))) {
      for (InetAddress address : addresses) {
        Optional<AddressPolicy.Blocked> blocked = AddressPolicy.check(address);
        if (blocked.isPresent()) {
          metrics.ssrfRejected("send", blocked.get().name());
          throw new BlockedAddressException(blocked.get());
        }
      }
    }
    return addresses.toArray(InetAddress[]::new);
  }

  @Override
  public String resolveCanonicalHostname(String host) {
    return host;
  }

  private static String unbracketed(String host) {
    String lower = host.toLowerCase(Locale.ROOT);
    return lower.startsWith("[") && lower.endsWith("]")
        ? lower.substring(1, lower.length() - 1)
        : lower;
  }
}
