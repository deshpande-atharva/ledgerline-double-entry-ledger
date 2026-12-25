# ADR-0030: SSRF protection with send-time address validation and connection pinning

- Status: Accepted
- Date: 2026-12-24

## Context

Webhook URLs are supplied by API clients and requested by Ledgerline's servers. Without care, a URL
can make Ledgerline call its own database, a cloud metadata endpoint (`169.254.169.254`) or other
internal services. Checking the URL only at registration is not enough: a host name can resolve to
a public address when it is registered and to a private one when a webhook is sent (DNS
rebinding), and a receiver can redirect to an internal address.

## Decision

- **Registration.** The URL must be absolute `https` with a host, no user information and no
  fragment, on a port outside a list of common internal-service ports (SSH, SMTP, DNS, databases,
  caches, brokers, container and cluster APIs; the list is in `WebhookUrl.BLOCKED_PORTS`). The host
  is resolved and every address is checked. Loopback, private (RFC 1918, RFC 4193 and site-local),
  link-local, carrier-grade NAT (100.64.0.0/10), multicast, unspecified and reserved or
  documentation ranges are refused; IPv4-mapped, IPv4-compatible and NAT64 IPv6 forms are checked
  as the IPv4 address they embed. Plain `http` and blocked addresses are allowed only for host
  names on an explicit allowlist, empty by default and set in the local and test profiles for
  loopback receivers.
- **Send time.** The address is resolved and checked again on every attempt, and the connection is
  made to the address that was checked. Apache HttpClient 5 (`httpclient5`, version managed by
  Spring Boot) takes a custom `DnsResolver`: the resolver validates every address it returns and
  fails the attempt with `BLOCKED_ADDRESS` if any is refused, and the client connects to exactly
  the addresses the resolver returned. The request keeps the URL's host name, so the `Host` header
  and TLS SNI and certificate validation use the name, not the address. The resolver is also
  consulted for IP literals, so a literal private address is refused at send time too.
- **No redirects, no proxies, no retries in the client.** Redirect handling is disabled; a 3xx is a
  failed attempt and is counted. Response bodies are read up to 256 bytes and the exchange is
  aborted after the total deadline.
- **Proxy settings are ignored.** A proxy would make the connection itself, outside the address
  check. Two layers could add one:
  - HttpClient's route planner. The client is built without `useSystemProperties()`, with no
    proxy and no `ProxySelector`, and with an explicit `DefaultRoutePlanner`, which always routes
    directly. In HttpClient 5.6.5 the builder otherwise picks `SystemDefaultRoutePlanner` (which
    consults the JVM's `ProxySelector`) only when a selector is set or system properties are
    enabled; the explicit planner keeps that true if the default changes.
  - The JDK socket. A socket created with `new Socket()` asks the default `ProxySelector` for a
    SOCKS proxy (`socksProxyHost`, `java.net.useSystemProxies`, or an application-installed
    selector) when it connects. A test showed HttpClient's default socket factory does exactly
    that: with a selector returning a SOCKS proxy, the request went to the proxy. The connection
    operator is therefore built with a socket factory that creates every socket with
    `Proxy.NO_PROXY`, so the selector is never consulted.
  Neither the JDK nor HttpClient reads proxy environment variables such as `HTTPS_PROXY`. A unit
  test sets the `http`, `https` and `socks` proxy properties, `java.net.useSystemProxies` and a
  default `ProxySelector` pointing at a trap listener, and checks that the request reaches the
  receiver directly and that neither the trap nor the selector is used; it fails with the stock
  socket factory.
- **Why not the JDK HttpClient.** `java.net.http.HttpClient` resolves host names internally and
  offers no supported hook to connect to a pre-validated address while keeping the host name for
  `Host` and SNI. Rewriting the URL to the address breaks certificate validation; validating and
  then letting the client resolve again leaves the rebinding window open.

## Consequences

- A host whose name resolves to both a public and a private address is refused as a whole.
- Receivers behind an outbound proxy cannot be reached; none is configured.
- Rejections are counted by stage (`registration`, `send`) and reason, without URLs.
- The address checks are unit tested per range, and the send path is tested with an injectable
  resolver that returns a public address at registration and a private one at send time.

## Revisit when

- An egress proxy or a network-level egress policy becomes available in deployment; it would be a
  second layer, not a replacement.
- Merchants need custom ports from the blocked list.
