package com.ledgerline;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.security.ApiKeyService;
import com.ledgerline.security.Scope;
import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.util.EnumSet;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.health.actuate.endpoint.HealthEndpoint;
import org.springframework.boot.health.contributor.Status;
import org.springframework.boot.test.context.SpringBootTest;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
class ApplicationContextIT extends SpringIntegrationTest {

  private static final HttpClient HTTP = HttpClient.newHttpClient();

  @Value("${local.server.port}")
  int port;

  @Autowired JsonMapper jsonMapper;

  @Autowired HealthEndpoint healthEndpoint;

  @Autowired ApiKeyService apiKeys;

  @Test
  void healthEndpointShowsOnlyOverallStatusToAnonymousCallers() throws Exception {
    HttpResponse<String> response = get("/actuator/health");

    assertThat(response.statusCode()).isEqualTo(200);
    JsonNode health = jsonMapper.readTree(response.body());
    assertThat(health.path("status").asString()).isEqualTo("UP");
    assertThat(health.has("components")).isFalse();
    assertThat(health.has("details")).isFalse();
    assertThat(health.has("groups")).isFalse();
    assertThat(health.propertyNames()).containsExactly("status");
  }

  @Test
  void databaseHealthContributorIsUp() {
    assertThat(healthEndpoint.healthForPath("db").getStatus()).isEqualTo(Status.UP);
  }

  @Test
  void infoEndpointRequiresAuthenticationAndExposesBuildInformation() throws Exception {
    assertThat(get("/actuator/info").statusCode()).isEqualTo(401);

    HttpResponse<String> response = get("/actuator/info", readToken());

    assertThat(response.statusCode()).isEqualTo(200);
    JsonNode info = jsonMapper.readTree(response.body());
    assertThat(info.path("build").path("artifact").asString()).isEqualTo("ledger-service");
  }

  @Test
  void onlyHealthInfoAndPrometheusActuatorEndpointsAreExposed() throws Exception {
    String admin =
        apiKeys
            .issue("actuator-admin", EnumSet.of(Scope.LEDGER_READ, Scope.LEDGER_ADMIN), null)
            .token();
    assertThat(get("/actuator/env", admin).statusCode()).isEqualTo(404);
    assertThat(get("/actuator/beans", admin).statusCode()).isEqualTo(404);
    assertThat(get("/actuator/metrics", admin).statusCode()).isEqualTo(404);
    assertThat(get("/actuator/prometheus", admin).statusCode()).isEqualTo(200);
  }

  private String readToken() {
    return apiKeys.issue("actuator-reader", EnumSet.of(Scope.LEDGER_READ), null).token();
  }

  private HttpResponse<String> get(String path) throws IOException, InterruptedException {
    return get(path, null);
  }

  private HttpResponse<String> get(String path, String token)
      throws IOException, InterruptedException {
    HttpRequest.Builder request =
        HttpRequest.newBuilder(URI.create("http://localhost:" + port + path)).GET();
    if (token != null) {
      request.header("Authorization", "Bearer " + token);
    }
    return HTTP.send(request.build(), HttpResponse.BodyHandlers.ofString());
  }
}
