package com.ledgerline.webhooks;

import com.sun.net.httpserver.HttpExchange;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.io.OutputStream;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.ArrayDeque;
import java.util.Deque;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.CopyOnWriteArrayList;
import java.util.concurrent.Executors;

/**
 * A webhook receiver on the loopback interface. It records every request and answers each path from
 * a script of responses, then with 200.
 */
public final class WebhookReceiver implements AutoCloseable {

  /** A recorded request. */
  public record Received(String path, Map<String, String> headers, byte[] body, Instant at) {

    public String header(String name) {
      return headers.get(name.toLowerCase(Locale.ROOT));
    }

    public String text() {
      return new String(body, StandardCharsets.UTF_8);
    }
  }

  /** One scripted response: a status, after an optional delay. */
  public record Reply(int status, long delayMillis, String location) {

    public static Reply status(int status) {
      return new Reply(status, 0, null);
    }

    public static Reply slow(long delayMillis) {
      return new Reply(200, delayMillis, null);
    }

    public static Reply redirect(String location) {
      return new Reply(302, 0, location);
    }
  }

  private final List<Received> received = new CopyOnWriteArrayList<>();
  private final Map<String, Deque<Reply>> scripts = new ConcurrentHashMap<>();
  private volatile long defaultDelayMillis;
  private HttpServer server;
  private int port;

  private WebhookReceiver() {}

  public static WebhookReceiver start() {
    WebhookReceiver receiver = new WebhookReceiver();
    receiver.listen(0);
    return receiver;
  }

  private synchronized void listen(int requestedPort) {
    try {
      server =
          HttpServer.create(
              new InetSocketAddress(InetAddress.getLoopbackAddress(), requestedPort), 50);
    } catch (IOException e) {
      throw new IllegalStateException(e);
    }
    server.createContext("/", this::handle);
    server.setExecutor(Executors.newCachedThreadPool());
    server.start();
    port = server.getAddress().getPort();
  }

  /** Stops answering; connections to the port are refused until {@link #restart}. */
  public synchronized void stop() {
    server.stop(0);
  }

  /** Answers again on the same port. */
  public synchronized void restart() {
    listen(port);
  }

  public String url(String path) {
    return "http://127.0.0.1:" + port + path;
  }

  public void script(String path, Reply... replies) {
    scripts.computeIfAbsent(path, p -> new ArrayDeque<>()).addAll(List.of(replies));
  }

  public void delayEveryReply(long millis) {
    defaultDelayMillis = millis;
  }

  public List<Received> received() {
    return List.copyOf(received);
  }

  public List<Received> received(String path) {
    return received.stream().filter(r -> r.path().equals(path)).toList();
  }

  private void handle(HttpExchange exchange) throws IOException {
    String path = exchange.getRequestURI().getPath();
    Map<String, String> headers = new ConcurrentHashMap<>();
    exchange
        .getRequestHeaders()
        .forEach((k, v) -> headers.put(k.toLowerCase(Locale.ROOT), v.getFirst()));
    byte[] body = exchange.getRequestBody().readAllBytes();
    received.add(new Received(path, headers, body, Instant.now()));
    Reply reply;
    Deque<Reply> script = scripts.get(path);
    synchronized (this) {
      reply = script == null ? null : script.pollFirst();
    }
    if (reply == null) {
      reply = new Reply(200, defaultDelayMillis, null);
    }
    if (reply.delayMillis() > 0) {
      try {
        Thread.sleep(reply.delayMillis());
      } catch (InterruptedException e) {
        Thread.currentThread().interrupt();
      }
    }
    if (reply.location() != null) {
      exchange.getResponseHeaders().add("Location", reply.location());
    }
    byte[] answer =
        ("{\"received\":true,\"status\":" + reply.status() + "}").getBytes(StandardCharsets.UTF_8);
    try {
      exchange.sendResponseHeaders(reply.status(), answer.length);
      try (OutputStream out = exchange.getResponseBody()) {
        out.write(answer);
      }
    } catch (IOException ignored) {
      exchange.close();
    }
  }

  @Override
  public void close() {
    server.stop(0);
  }
}
