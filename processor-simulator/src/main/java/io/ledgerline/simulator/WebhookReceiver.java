package io.ledgerline.simulator;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.util.Map;
import java.util.TreeMap;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicLong;

/**
 * A merchant webhook endpoint for fault-injection runs. It accepts every POST to {@code /hooks}
 * with 200 and counts requests by delivery id and by event id; {@code GET /received} returns the
 * counts as JSON. It does not verify signatures: it observes what was delivered, and faults are
 * injected on the network in front of it.
 */
public final class WebhookReceiver {

  private final Map<String, AtomicLong> byDelivery = new ConcurrentHashMap<>();
  private final Map<String, AtomicLong> byEvent = new ConcurrentHashMap<>();
  private final AtomicLong requests = new AtomicLong();
  private final HttpServer server;

  public WebhookReceiver(int port) throws IOException {
    server = HttpServer.create(new InetSocketAddress(port), 0);
    server.setExecutor(Executors.newFixedThreadPool(8));
    server.createContext("/hooks", this::receive);
    server.createContext("/received", this::report);
  }

  public void start() {
    server.start();
  }

  public void stop() {
    server.stop(0);
  }

  public int port() {
    return server.getAddress().getPort();
  }

  private void receive(HttpExchange exchange) throws IOException {
    try (exchange;
        InputStream body = exchange.getRequestBody()) {
      body.readAllBytes();
      if (!"POST".equals(exchange.getRequestMethod())) {
        exchange.sendResponseHeaders(405, -1);
        return;
      }
      requests.incrementAndGet();
      count(byDelivery, exchange.getRequestHeaders().getFirst("Ledgerline-Delivery-Id"));
      count(byEvent, exchange.getRequestHeaders().getFirst("Ledgerline-Event-Id"));
      exchange.sendResponseHeaders(200, -1);
    }
  }

  private static void count(Map<String, AtomicLong> counts, String id) {
    if (id != null && !id.isBlank()) {
      counts.computeIfAbsent(id, k -> new AtomicLong()).incrementAndGet();
    }
  }

  private void report(HttpExchange exchange) throws IOException {
    try (exchange) {
      exchange.getRequestBody().readAllBytes();
      byte[] json =
          ("{\"requests\":"
                  + requests.get()
                  + ",\"deliveries\":"
                  + render(byDelivery)
                  + ",\"events\":"
                  + render(byEvent)
                  + "}")
              .getBytes(StandardCharsets.UTF_8);
      exchange.getResponseHeaders().set("Content-Type", "application/json");
      exchange.sendResponseHeaders(200, json.length);
      try (OutputStream out = exchange.getResponseBody()) {
        out.write(json);
      }
    }
  }

  private static String render(Map<String, AtomicLong> counts) {
    StringBuilder json = new StringBuilder("{");
    new TreeMap<>(counts)
        .forEach((id, n) -> {
          if (json.length() > 1) {
            json.append(',');
          }
          json.append('"').append(id.replace("\"", "")).append("\":").append(n.get());
        });
    return json.append('}').toString();
  }

  public static void main(String[] args) throws IOException {
    int port = Integer.parseInt(System.getenv().getOrDefault("WEBHOOK_RECEIVER_PORT", "9000"));
    new WebhookReceiver(port).start();
  }
}
