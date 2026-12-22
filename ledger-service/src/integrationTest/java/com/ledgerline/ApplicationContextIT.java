package com.ledgerline;

import static org.assertj.core.api.Assertions.assertThat;

import java.io.IOException;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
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

  @Test
  void healthEndpointShowsOnlyOverallStatusToAnonymousCallers() throws Exception {
    HttpResponse<String> response = get("/actuator/health");

    assertThat(response.statusCode()).isEqualTo(200);
    JsonNode health = jsonMapper.readTree(response.body());
    assertThat(health.path("status").asString()).isEqualTo("UP");
    assertThat(health.has("components")).isFalse();
    assertThat(health.has("details")).isFalse();
  }

  @Test
  void databaseHealthContributorIsUp() {
    assertThat(healthEndpoint.healthForPath("db").getStatus()).isEqualTo(Status.UP);
  }

  @Test
  void infoEndpointExposesBuildInformation() throws Exception {
    HttpResponse<String> response = get("/actuator/info");

    assertThat(response.statusCode()).isEqualTo(200);
    JsonNode info = jsonMapper.readTree(response.body());
    assertThat(info.path("build").path("artifact").asString()).isEqualTo("ledger-service");
  }

  @Test
  void onlyHealthAndInfoActuatorEndpointsAreExposed() throws Exception {
    assertThat(get("/actuator/env").statusCode()).isEqualTo(404);
    assertThat(get("/actuator/beans").statusCode()).isEqualTo(404);
    assertThat(get("/actuator/metrics").statusCode()).isEqualTo(404);
  }

  private HttpResponse<String> get(String path) throws IOException, InterruptedException {
    HttpRequest request =
        HttpRequest.newBuilder(URI.create("http://localhost:" + port + path)).GET().build();
    return HTTP.send(request, HttpResponse.BodyHandlers.ofString());
  }
}
