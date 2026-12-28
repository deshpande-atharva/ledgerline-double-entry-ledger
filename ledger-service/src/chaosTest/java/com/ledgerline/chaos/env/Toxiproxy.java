package com.ledgerline.chaos.env;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.time.Duration;
import java.util.Map;
import tools.jackson.databind.json.JsonMapper;

/** Client of the Toxiproxy REST API that sits between the application and its dependencies. */
public final class Toxiproxy {

  public static final String POSTGRES = "postgres";
  public static final String KAFKA = "kafka";
  public static final String SCHEMA_REGISTRY = "schema-registry";
  public static final String SIMULATOR_A = "simulator-a";
  public static final String SIMULATOR_B = "simulator-b";
  public static final String RECEIVER = "webhook-receiver";

  private static final JsonMapper JSON = JsonMapper.builder().build();
  private final HttpClient http =
      HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(5)).build();
  private final String baseUrl;

  public Toxiproxy(String baseUrl) {
    this.baseUrl = baseUrl;
  }

  /**
   * Adds a toxic; {@code stream} is {@code upstream} (towards the service) or {@code downstream}.
   */
  public void add(
      String proxy, String name, String type, String stream, Map<String, Object> attributes) {
    ChaosEnvironment.log(
        "toxic " + proxy + "/" + name + " " + type + " " + stream + " " + attributes);
    send(
        "POST",
        "/proxies/" + proxy + "/toxics",
        Map.of(
            "name",
            name,
            "type",
            type,
            "stream",
            stream,
            "toxicity",
            1.0,
            "attributes",
            attributes));
  }

  public void remove(String proxy, String name) {
    ChaosEnvironment.log("remove toxic " + proxy + "/" + name);
    send("DELETE", "/proxies/" + proxy + "/toxics/" + name, null);
  }

  /** Disables or enables a proxy: disabled, it refuses new connections and drops open ones. */
  public void enabled(String proxy, boolean enabled) {
    ChaosEnvironment.log((enabled ? "enable " : "disable ") + proxy);
    send("POST", "/proxies/" + proxy, Map.of("enabled", enabled));
  }

  /** Enables every proxy and removes every toxic. */
  public void reset() {
    send("POST", "/reset", null);
  }

  public void latency(String proxy, String stream, int millis, int jitter) {
    add(proxy, "latency-" + stream, "latency", stream, Map.of("latency", millis, "jitter", jitter));
  }

  private void send(String method, String path, Object body) {
    try {
      HttpRequest.Builder request =
          HttpRequest.newBuilder(URI.create(baseUrl + path)).timeout(Duration.ofSeconds(10));
      request.method(
          method,
          body == null
              ? HttpRequest.BodyPublishers.noBody()
              : HttpRequest.BodyPublishers.ofString(JSON.writeValueAsString(body)));
      HttpResponse<String> response =
          http.send(request.build(), HttpResponse.BodyHandlers.ofString());
      if (response.statusCode() >= 300) {
        throw new IllegalStateException(
            "toxiproxy "
                + method
                + " "
                + path
                + " -> "
                + response.statusCode()
                + " "
                + response.body());
      }
    } catch (IOException e) {
      throw new IllegalStateException("toxiproxy unreachable: " + e.getMessage(), e);
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new IllegalStateException(e);
    }
  }
}
