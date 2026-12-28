package com.ledgerline.chaos.api;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.UUID;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

/**
 * A small JSON-over-HTTP client. Transport failures are returned as a response with status 0
 * instead of thrown, because under fault injection they are an expected outcome to classify.
 */
public class HttpJson {

  public static final JsonMapper JSON = JsonMapper.builder().build();

  /** One response; {@code status} 0 means no HTTP response was received. */
  public record Response(int status, JsonNode body, String raw, String error) {

    public boolean ok() {
      return status >= 200 && status < 300;
    }

    /** Whether the outcome is unknown to the client: no response, a gateway error or a 5xx. */
    public boolean indeterminate() {
      return status == 0 || status >= 500;
    }

    public JsonNode path(String field) {
      return body.path(field);
    }

    public Response require(int... expected) {
      for (int e : expected) {
        if (status == e) {
          return this;
        }
      }
      throw new IllegalStateException(
          "unexpected response " + status + ": " + (error != null ? error : raw));
    }
  }

  private final HttpClient http =
      HttpClient.newBuilder()
          .connectTimeout(Duration.ofSeconds(5))
          .version(HttpClient.Version.HTTP_1_1)
          .build();
  private final String baseUrl;
  private final Duration timeout;

  public HttpJson(String baseUrl, Duration timeout) {
    this.baseUrl = baseUrl;
    this.timeout = timeout;
  }

  public String baseUrl() {
    return baseUrl;
  }

  protected HttpRequest.Builder request(String path) {
    return HttpRequest.newBuilder(URI.create(baseUrl + path)).timeout(timeout);
  }

  public Response send(String method, String path, Object body, String idempotencyKey) {
    HttpRequest.Builder r = request(path).header("Accept", "application/json");
    if (idempotencyKey != null) {
      r.header("Idempotency-Key", idempotencyKey);
    }
    if (body == null) {
      r.method(method, HttpRequest.BodyPublishers.noBody());
    } else {
      r.header("Content-Type", "application/json");
      String text = body instanceof String s ? s : JSON.writeValueAsString(body);
      r.method(method, HttpRequest.BodyPublishers.ofString(text));
    }
    return execute(r.build());
  }

  public Response get(String path) {
    return send("GET", path, null, null);
  }

  public Response post(String path, Object body) {
    return send("POST", path, body, null);
  }

  public Response put(String path, Object body) {
    return send("PUT", path, body, null);
  }

  public String getText(String path) {
    Response r = execute(request(path).GET().build());
    r.require(200);
    return r.raw();
  }

  public Response multipart(String path, String fileName, byte[] content) {
    String boundary = "chaos" + UUID.randomUUID().toString().replace("-", "");
    byte[] head =
        ("--"
                + boundary
                + "\r\nContent-Disposition: form-data; name=\"file\"; filename=\""
                + fileName
                + "\"\r\nContent-Type: application/octet-stream\r\n\r\n")
            .getBytes(StandardCharsets.UTF_8);
    byte[] tail = ("\r\n--" + boundary + "--\r\n").getBytes(StandardCharsets.UTF_8);
    byte[] all = new byte[head.length + content.length + tail.length];
    System.arraycopy(head, 0, all, 0, head.length);
    System.arraycopy(content, 0, all, head.length, content.length);
    System.arraycopy(tail, 0, all, head.length + content.length, tail.length);
    return execute(
        request(path)
            .header("Content-Type", "multipart/form-data; boundary=" + boundary)
            .POST(HttpRequest.BodyPublishers.ofByteArray(all))
            .build());
  }

  private Response execute(HttpRequest request) {
    try {
      HttpResponse<String> response = http.send(request, HttpResponse.BodyHandlers.ofString());
      String raw = response.body();
      JsonNode node;
      try {
        node = raw == null || raw.isBlank() ? JSON.createObjectNode() : JSON.readTree(raw);
      } catch (RuntimeException notJson) {
        node = JSON.createObjectNode();
      }
      return new Response(response.statusCode(), node, raw, null);
    } catch (IOException e) {
      return new Response(
          0, JSON.createObjectNode(), "", e.getClass().getSimpleName() + ": " + e.getMessage());
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new IllegalStateException(e);
    }
  }
}
