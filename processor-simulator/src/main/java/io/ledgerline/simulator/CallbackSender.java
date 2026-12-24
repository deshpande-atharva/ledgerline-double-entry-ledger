package io.ledgerline.simulator;

import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.security.GeneralSecurityException;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Deque;
import java.util.HexFormat;
import java.util.List;
import java.util.UUID;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.atomic.AtomicLong;
import javax.crypto.Mac;
import javax.crypto.spec.SecretKeySpec;
import org.springframework.beans.factory.DisposableBean;
import org.springframework.stereotype.Component;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ObjectNode;

/**
 * Sends a signed callback after each processed authorization, capture, cancel and refund, on a
 * virtual thread so the API answer is never held up. Fences send no callback.
 *
 * <p>Headers: {@code Processor-Timestamp} (epoch seconds) and {@code Processor-Signature}, the hex
 * HMAC-SHA256 of {@code timestamp + "." + body} under the configured shared secret. A delivery that
 * fails or is not answered 2xx is retried a few times with a growing pause.
 */
@Component
public class CallbackSender implements DisposableBean {

  /** Callback configuration; a disabled or unconfigured sender sends nothing. */
  public record Settings(boolean enabled, String url, String secret, long delayMillis) {
    static final Settings OFF = new Settings(false, null, null, 0);
  }

  private static final int MAX_DELIVERIES = 5;

  private final JsonMapper json;
  private final ExecutorService executor = Executors.newVirtualThreadPerTaskExecutor();
  private final HttpClient client =
      HttpClient.newBuilder()
          .version(HttpClient.Version.HTTP_1_1)
          .connectTimeout(Duration.ofSeconds(2))
          .build();
  private final Deque<CallbackMode> scripted = new ArrayDeque<>();
  private final List<String> held = new ArrayList<>();
  private final AtomicLong sent = new AtomicLong();
  private final AtomicLong delivered = new AtomicLong();
  private final AtomicLong inFlight = new AtomicLong();
  private volatile Settings settings = Settings.OFF;

  CallbackSender(JsonMapper json) {
    this.json = json;
  }

  public Settings settings() {
    return settings;
  }

  public void configure(Settings newSettings) {
    settings = newSettings == null ? Settings.OFF : newSettings;
  }

  /** Applies {@code mode} to the callbacks of the next {@code count} processed operations. */
  public synchronized void script(CallbackMode mode, int count) {
    for (int i = 0; i < count; i++) {
      scripted.addLast(mode);
    }
  }

  /** Sends every held callback, in the order they were held. */
  public void releaseHeld() {
    List<String> release;
    synchronized (this) {
      release = List.copyOf(held);
      held.clear();
    }
    Settings s = settings;
    release.forEach(body -> dispatch(s, body, 0));
  }

  public synchronized int heldCount() {
    return held.size();
  }

  /** Delivery attempts made, retries included. */
  public long sent() {
    return sent.get();
  }

  /** Deliveries answered 2xx. */
  public long delivered() {
    return delivered.get();
  }

  /** Callbacks waiting to be sent or being retried. */
  public long inFlight() {
    return inFlight.get();
  }

  public synchronized void reset() {
    scripted.clear();
    held.clear();
    sent.set(0);
    delivered.set(0);
    settings = Settings.OFF;
  }

  /** Builds and schedules the callback of a processed operation. */
  void processed(Operation operation, String key, Reply result) {
    Settings s = settings;
    if (!s.enabled() || s.url() == null || s.secret() == null) {
      return;
    }
    CallbackMode mode;
    synchronized (this) {
      mode = scripted.isEmpty() ? CallbackMode.NORMAL : scripted.pollFirst();
    }
    if (mode == CallbackMode.SUPPRESSED) {
      return;
    }
    String body = body(operation, key, result, mode == CallbackMode.CONFLICTING);
    switch (mode) {
      case HELD -> {
        synchronized (this) {
          held.add(body);
        }
      }
      case DUPLICATE -> {
        dispatch(s, body, s.delayMillis());
        dispatch(s, body, s.delayMillis());
      }
      default -> dispatch(s, body, s.delayMillis());
    }
  }

  private String body(Operation operation, String key, Reply result, boolean conflicting) {
    JsonNode answer = json.readTree(result.body());
    String outcome = outcome(result.status(), answer.path("status").asString(""));
    if (conflicting) {
      outcome = "SUCCEEDED".equals(outcome) ? "FAILED" : "SUCCEEDED";
    }
    ObjectNode callback = json.createObjectNode();
    callback.put("eventId", "evt_" + UUID.randomUUID().toString().replace("-", ""));
    callback.put("operation", operation.name());
    callback.put("idempotencyKey", key);
    callback.put("outcome", outcome);
    if (answer.hasNonNull("reference")) {
      callback.put("reference", answer.path("reference").asString());
    }
    if (answer.hasNonNull("amountMinor")) {
      callback.put("amountMinor", answer.path("amountMinor").asLong());
    }
    if (answer.hasNonNull("currency")) {
      callback.put("currency", answer.path("currency").asString());
    }
    callback.put("occurredAt", Instant.now().toString());
    return json.writeValueAsString(callback);
  }

  private static String outcome(int status, String answerStatus) {
    if (status >= 400) {
      return "FAILED";
    }
    return "DECLINED".equals(answerStatus) ? "DECLINED" : "SUCCEEDED";
  }

  private void dispatch(Settings s, String body, long delayMillis) {
    inFlight.incrementAndGet();
    executor.execute(() -> {
      try {
        sleep(delayMillis);
        for (int delivery = 1; delivery <= MAX_DELIVERIES; delivery++) {
          if (deliver(s, body)) {
            delivered.incrementAndGet();
            return;
          }
          sleep(200L * delivery);
        }
      } finally {
        inFlight.decrementAndGet();
      }
    });
  }

  private boolean deliver(Settings s, String body) {
    sent.incrementAndGet();
    String timestamp = Long.toString(Instant.now().getEpochSecond());
    try {
      HttpResponse<Void> response =
          client.send(
              HttpRequest.newBuilder(URI.create(s.url()))
                  .timeout(Duration.ofSeconds(5))
                  .header("Content-Type", "application/json")
                  .header("Processor-Timestamp", timestamp)
                  .header("Processor-Signature", sign(s.secret(), timestamp, body))
                  .POST(HttpRequest.BodyPublishers.ofString(body))
                  .build(),
              HttpResponse.BodyHandlers.discarding());
      return response.statusCode() / 100 == 2;
    } catch (java.io.IOException e) {
      return false;
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      return false;
    }
  }

  /** The hex HMAC-SHA256 of {@code timestamp + "." + body}. */
  public static String sign(String secret, String timestamp, String body) {
    try {
      Mac mac = Mac.getInstance("HmacSHA256");
      mac.init(new SecretKeySpec(secret.getBytes(StandardCharsets.UTF_8), "HmacSHA256"));
      return HexFormat.of()
          .formatHex(mac.doFinal((timestamp + "." + body).getBytes(StandardCharsets.UTF_8)));
    } catch (GeneralSecurityException e) {
      throw new IllegalStateException("HmacSHA256 is unavailable", e);
    }
  }

  private static void sleep(long millis) {
    if (millis <= 0) {
      return;
    }
    try {
      Thread.sleep(millis);
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
    }
  }

  @Override
  public void destroy() {
    executor.shutdownNow();
  }
}
