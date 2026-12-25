package com.ledgerline.webhooks.http;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.webhooks.application.HostResolver;
import com.ledgerline.webhooks.application.TestWebhookSettings;
import com.ledgerline.webhooks.application.WebhookMetrics;
import com.ledgerline.webhooks.application.WebhookSender;
import com.ledgerline.webhooks.domain.SendResult;
import com.ledgerline.webhooks.domain.WebhookUrl;
import com.sun.net.httpserver.HttpServer;
import io.micrometer.core.instrument.simple.SimpleMeterRegistry;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.net.Proxy;
import java.net.ProxySelector;
import java.net.ServerSocket;
import java.net.SocketAddress;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.List;
import java.util.Map;
import java.util.Properties;
import java.util.Set;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

class HttpClientWebhookSenderTest {

  private static final Set<String> ALLOWLIST = Set.of("localhost", "127.0.0.1");
  private static final byte[] BODY = "{\"id\":\"e\"}".getBytes(StandardCharsets.UTF_8);

  private HttpServer server;
  private final AtomicInteger requests = new AtomicInteger();
  private final List<Map<String, String>> headers = new CopyOnWriteArrayList<>();
  private final Map<String, InetAddress[]> dns = new ConcurrentHashMap<>();
  private SimpleMeterRegistry registry;
  private HttpClientWebhookSender sender;

  @BeforeEach
  void start() throws IOException {
    server = HttpServer.create(new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0);
    server.createContext(
        "/ok",
        exchange -> {
          record(exchange);
          exchange.getRequestBody().readAllBytes();
          exchange.sendResponseHeaders(204, -1);
          exchange.close();
        });
    server.createContext("/error", exchange -> respond(exchange, 500, "boom"));
    server.createContext("/gone", exchange -> respond(exchange, 410, "gone"));
    server.createContext(
        "/redirect",
        exchange -> {
          record(exchange);
          exchange.getResponseHeaders().add("Location", "/ok");
          exchange.sendResponseHeaders(302, -1);
          exchange.close();
        });
    server.createContext("/large", exchange -> respond(exchange, 200, "x".repeat(10_000)));
    server.createContext(
        "/binary",
        exchange -> {
          record(exchange);
          byte[] body = {0, 1, (byte) 0xff, 'o', 'k', '\n', 0x1b};
          exchange.sendResponseHeaders(400, body.length);
          try (OutputStream out = exchange.getResponseBody()) {
            out.write(body);
          }
        });
    server.createContext(
        "/slow",
        exchange -> {
          record(exchange);
          try {
            Thread.sleep(5_000);
          } catch (InterruptedException e) {
            Thread.currentThread().interrupt();
          }
          exchange.sendResponseHeaders(200, -1);
          exchange.close();
        });
    server.setExecutor(java.util.concurrent.Executors.newCachedThreadPool());
    server.start();
    registry = new SimpleMeterRegistry();
    HostResolver resolver =
        host -> {
          InetAddress[] scripted = dns.get(host);
          return scripted != null ? List.of(scripted) : HostResolver.system().resolve(host);
        };
    sender =
        new HttpClientWebhookSender(
            TestWebhookSettings.with(
                Map.of(), null, List.copyOf(ALLOWLIST), Duration.ofMillis(1_500)),
            resolver,
            new WebhookMetrics(registry));
  }

  @AfterEach
  void stop() throws IOException {
    server.stop(0);
    sender.destroy();
  }

  @Test
  void a2xxIsReportedWithTheRequestHeaders() {
    SendResult result = post("http://127.0.0.1:" + port() + "/ok");
    assertThat(result.httpStatus()).contains(204);
    assertThat(result.succeeded()).isTrue();
    assertThat(headers)
        .singleElement()
        .satisfies(h -> {
          assertThat(h).containsEntry("ledgerline-signature", "t=1,v1=00");
          assertThat(h.get("content-type")).startsWith("application/json");
        });
  }

  @Test
  void proxySettingsOfTheJvmAreIgnored() throws Exception {
    Properties saved = (Properties) System.getProperties().clone();
    ProxySelector savedSelector = ProxySelector.getDefault();
    AtomicInteger proxied = new AtomicInteger();
    AtomicInteger selected = new AtomicInteger();
    try (ServerSocket trap = new ServerSocket(0, 50, InetAddress.getLoopbackAddress())) {
      Thread acceptor =
          Thread.ofVirtual()
              .start(() -> {
                while (!trap.isClosed()) {
                  try {
                    trap.accept().close();
                    proxied.incrementAndGet();
                  } catch (IOException e) {
                    return;
                  }
                }
              });
      String trapPort = Integer.toString(trap.getLocalPort());
      for (String scheme : List.of("http", "https")) {
        System.setProperty(scheme + ".proxyHost", "127.0.0.1");
        System.setProperty(scheme + ".proxyPort", trapPort);
      }
      System.setProperty("http.nonProxyHosts", "");
      System.setProperty("socksProxyHost", "127.0.0.1");
      System.setProperty("socksProxyPort", trapPort);
      System.setProperty("java.net.useSystemProxies", "true");
      InetSocketAddress trapAddress = new InetSocketAddress("127.0.0.1", trap.getLocalPort());
      ProxySelector.setDefault(
          new ProxySelector() {
            @Override
            public List<Proxy> select(URI uri) {
              selected.incrementAndGet();
              Proxy.Type type =
                  uri.getScheme().startsWith("socket") ? Proxy.Type.SOCKS : Proxy.Type.HTTP;
              return List.of(new Proxy(type, trapAddress));
            }

            @Override
            public void connectFailed(URI uri, SocketAddress address, IOException e) {}
          });
      HttpClientWebhookSender proxiedSender =
          new HttpClientWebhookSender(
              TestWebhookSettings.with(
                  Map.of(), null, List.copyOf(ALLOWLIST), Duration.ofMillis(1_500)),
              host -> HostResolver.system().resolve(host),
              new WebhookMetrics(registry));
      try {
        SendResult result =
            proxiedSender.post(
                WebhookUrl.parse("http://127.0.0.1:" + port() + "/ok", ALLOWLIST),
                BODY,
                Map.of("Ledgerline-Signature", "t=1,v1=00"));
        assertThat(result.httpStatus()).contains(204);
        assertThat(requests.get()).isEqualTo(1);
      } finally {
        proxiedSender.destroy();
        trap.close();
        acceptor.join(Duration.ofSeconds(5));
      }
    } finally {
      System.setProperties(saved);
      ProxySelector.setDefault(savedSelector);
    }
    assertThat(proxied.get()).isZero();
    assertThat(selected.get()).isZero();
  }

  @Test
  void redirectsAreNotFollowed() {
    SendResult result = post("http://127.0.0.1:" + port() + "/redirect");
    assertThat(result.httpStatus()).contains(302);
    assertThat(result.redirect()).isTrue();
    assertThat(requests.get()).isEqualTo(1);
  }

  @Test
  void onlyTheFirstBytesOfTheResponseAreKept() {
    SendResult large = post("http://127.0.0.1:" + port() + "/large");
    assertThat(large.excerpt()).get().satisfies(e -> assertThat(e).hasSize(256));
    SendResult binary = post("http://127.0.0.1:" + port() + "/binary");
    assertThat(binary.httpStatus()).contains(400);
    assertThat(binary.excerpt())
        .get()
        .satisfies(e -> {
          assertThat(e).doesNotContain("\u0000").doesNotContain("\u001b").contains("ok");
          assertThat(e.getBytes(StandardCharsets.UTF_8).length).isLessThanOrEqualTo(1024);
        });
    assertThat(post("http://127.0.0.1:" + port() + "/error").excerpt()).contains("boom");
  }

  @Test
  void aSlowReceiverTimesOut() {
    long start = System.nanoTime();
    SendResult result = post("http://127.0.0.1:" + port() + "/slow");
    assertThat(result.errorClass()).contains("TIMEOUT");
    assertThat(Duration.ofNanos(System.nanoTime() - start)).isLessThan(Duration.ofSeconds(4));
  }

  @Test
  void aClosedPortIsAConnectionRefusal() throws IOException {
    int closed;
    try (ServerSocket socket = new ServerSocket(0, 1, InetAddress.getLoopbackAddress())) {
      closed = socket.getLocalPort();
    }
    assertThat(post("http://127.0.0.1:" + closed + "/ok").errorClass())
        .contains("CONNECTION_REFUSED");
  }

  @Test
  void aHostResolvingToAPrivateAddressIsBlockedBeforeConnecting() throws IOException {
    dns.put("rebind.example", new InetAddress[] {InetAddress.getByName("127.0.0.1")});
    SendResult result = post("https://rebind.example:" + port() + "/ok");
    assertThat(result.errorClass()).contains(WebhookSender.BLOCKED_ADDRESS);
    assertThat(requests.get()).isZero();
    assertThat(
            registry
                .get("ledger.webhooks.ssrf.rejections")
                .tag("stage", "send")
                .tag("reason", "loopback")
                .counter()
                .count())
        .isEqualTo(1);
  }

  @Test
  void oneBlockedAddressAmongPublicOnesBlocksTheHost() throws IOException {
    dns.put(
        "mixed.example",
        new InetAddress[] {
          InetAddress.getByName("93.184.216.34"), InetAddress.getByName("169.254.169.254")
        });
    assertThat(post("https://mixed.example/ok").errorClass())
        .contains(WebhookSender.BLOCKED_ADDRESS);
  }

  @Test
  void addressLiteralsAreCheckedToo() {
    long start = System.nanoTime();
    assertThat(post("https://169.254.169.254/latest/meta-data").errorClass())
        .contains(WebhookSender.BLOCKED_ADDRESS);
    assertThat(post("https://10.255.255.1/hook").errorClass())
        .contains(WebhookSender.BLOCKED_ADDRESS);
    assertThat(post("https://[::ffff:127.0.0.1]:" + port() + "/ok").errorClass())
        .contains(WebhookSender.BLOCKED_ADDRESS);
    assertThat(Duration.ofNanos(System.nanoTime() - start)).isLessThan(Duration.ofSeconds(2));
    assertThat(requests.get()).isZero();
  }

  @Test
  void anUnresolvableHostIsADnsFailure() {
    assertThat(post("https://no-such-host.invalid/hook").errorClass()).contains("DNS_FAILURE");
  }

  private SendResult post(String url) {
    return sender.post(
        WebhookUrl.parse(url, ALLOWLIST), BODY, Map.of("Ledgerline-Signature", "t=1,v1=00"));
  }

  private int port() {
    return server.getAddress().getPort();
  }

  private void record(com.sun.net.httpserver.HttpExchange exchange) {
    requests.incrementAndGet();
    Map<String, String> h = new ConcurrentHashMap<>();
    exchange
        .getRequestHeaders()
        .forEach((k, v) -> h.put(k.toLowerCase(java.util.Locale.ROOT), v.getFirst()));
    headers.add(h);
  }

  private void respond(com.sun.net.httpserver.HttpExchange exchange, int status, String body)
      throws IOException {
    record(exchange);
    exchange.getRequestBody().readAllBytes();
    byte[] bytes = body.getBytes(StandardCharsets.UTF_8);
    exchange.sendResponseHeaders(status, bytes.length);
    try (OutputStream out = exchange.getResponseBody()) {
      out.write(bytes);
    }
  }
}
