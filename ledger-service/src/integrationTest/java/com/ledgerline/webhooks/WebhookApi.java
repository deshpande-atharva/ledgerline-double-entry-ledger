package com.ledgerline.webhooks;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ApiIntegrationTest.Response;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.springframework.http.HttpMethod;

/** Webhook API calls used by the webhook tests. */
public final class WebhookApi {

  /** Sends one request. */
  @FunctionalInterface
  public interface Caller {
    Response call(
        HttpMethod method, String path, String token, Map<String, String> headers, String body);
  }

  /** A registered endpoint with its plaintext secret. */
  public record Endpoint(UUID id, String secret) {}

  private final Caller caller;

  public WebhookApi(Caller caller) {
    this.caller = caller;
  }

  public Response create(
      String token, UUID merchantId, String key, String url, List<String> events) {
    return post(
        token,
        "/v1/merchants/" + merchantId + "/webhook-endpoints",
        key,
        "{\"url\":\"%s\",\"enabledEvents\":[%s]}"
            .formatted(url, String.join(",", events.stream().map(e -> "\"" + e + "\"").toList())));
  }

  public Endpoint register(String token, UUID merchantId, String url, String... events) {
    Response created =
        create(token, merchantId, UUID.randomUUID().toString(), url, List.of(events));
    assertThat(created.status()).as(created.text()).isEqualTo(201);
    return new Endpoint(
        UUID.fromString(created.json().path("endpoint").path("id").asString()),
        created.json().path("secret").asString());
  }

  public Response post(String token, String path, String key, String body) {
    Map<String, String> headers = new HashMap<>();
    if (key != null) {
      headers.put("Idempotency-Key", key);
    }
    return caller.call(HttpMethod.POST, path, token, headers, body);
  }

  public Response get(String token, String path) {
    return caller.call(HttpMethod.GET, path, token, Map.of(), null);
  }

  public Response patch(String token, UUID endpointId, String body) {
    return caller.call(
        HttpMethod.PATCH, "/v1/webhook-endpoints/" + endpointId, token, Map.of(), body);
  }

  public Response rotate(String token, UUID endpointId, String key) {
    return post(token, "/v1/webhook-endpoints/" + endpointId + "/secret-rotations", key, null);
  }

  public Response test(String token, UUID endpointId) {
    return post(token, "/v1/webhook-endpoints/" + endpointId + "/test", null, null);
  }

  public Response redeliver(String token, UUID deliveryId, String key) {
    return post(token, "/v1/webhook-deliveries/" + deliveryId + "/redeliveries", key, null);
  }

  public Response delivery(String token, UUID deliveryId) {
    return get(token, "/v1/webhook-deliveries/" + deliveryId);
  }
}
