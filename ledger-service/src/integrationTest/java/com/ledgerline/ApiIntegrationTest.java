package com.ledgerline;

import com.ledgerline.security.ApiKeyService;
import com.ledgerline.security.IssuedApiKey;
import com.ledgerline.security.Scope;
import com.ledgerline.webhooks.WebhookTestBeans;
import java.net.http.HttpClient;
import java.nio.charset.StandardCharsets;
import java.time.Duration;
import java.util.Arrays;
import java.util.EnumSet;
import java.util.HashMap;
import java.util.Map;
import java.util.UUID;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.context.annotation.Import;
import org.springframework.http.HttpHeaders;
import org.springframework.http.HttpMethod;
import org.springframework.http.MediaType;
import org.springframework.http.client.JdkClientHttpRequestFactory;
import org.springframework.web.client.RestClient;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

/** Base for tests that drive the application over real HTTP with API keys. */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.RANDOM_PORT)
@Import(WebhookTestBeans.class)
public abstract class ApiIntegrationTest extends SpringIntegrationTest {

  /**
   * A response that never arrives fails the test instead of hanging the build. Generous enough for
   * the slowest expected request: a posting that waits out every lock timeout and retry.
   */
  private static final JdkClientHttpRequestFactory REQUEST_FACTORY = requestFactory();

  private static JdkClientHttpRequestFactory requestFactory() {
    JdkClientHttpRequestFactory factory =
        new JdkClientHttpRequestFactory(
            HttpClient.newBuilder().connectTimeout(Duration.ofSeconds(10)).build());
    factory.setReadTimeout(Duration.ofSeconds(90));
    return factory;
  }

  @Value("${local.server.port}")
  protected int port;

  @Autowired protected ApiKeyService apiKeys;
  @Autowired protected JsonMapper json;

  /** A response with its raw body, so tests can compare bytes exactly. */
  public record Response(int status, HttpHeaders headers, byte[] body, JsonMapper mapper) {

    public String text() {
      return new String(body, StandardCharsets.UTF_8);
    }

    public JsonNode json() {
      return mapper.readTree(body);
    }

    public String code() {
      return json().path("code").asString();
    }
  }

  protected String issueKey(Scope... scopes) {
    return apiKeys
        .issue("test-" + UUID.randomUUID(), EnumSet.copyOf(Arrays.asList(scopes)), null)
        .token();
  }

  protected IssuedApiKey issueKeyForLedger(UUID ledgerId, Scope... scopes) {
    return apiKeys.issue(
        "test-" + UUID.randomUUID(), EnumSet.copyOf(Arrays.asList(scopes)), ledgerId);
  }

  protected String allScopesKey() {
    return issueKey(Scope.LEDGER_READ, Scope.LEDGER_POST, Scope.LEDGER_ADMIN);
  }

  protected Response get(String path, String token) {
    return call(HttpMethod.GET, path, token, Map.of(), null);
  }

  protected Response post(String path, String token, String body) {
    return call(HttpMethod.POST, path, token, Map.of(), body);
  }

  protected Response postIdempotent(String path, String token, String idempotencyKey, String body) {
    return call(HttpMethod.POST, path, token, Map.of("Idempotency-Key", idempotencyKey), body);
  }

  protected Response postTransaction(
      UUID ledgerId, String token, String idempotencyKey, String body) {
    Map<String, String> headers = new HashMap<>();
    if (idempotencyKey != null) {
      headers.put("Idempotency-Key", idempotencyKey);
    }
    return call(HttpMethod.POST, "/v1/ledgers/" + ledgerId + "/transactions", token, headers, body);
  }

  protected Response call(
      HttpMethod method, String path, String token, Map<String, String> headers, String body) {
    RestClient.RequestBodySpec request =
        RestClient.builder()
            .baseUrl("http://localhost:" + port)
            .requestFactory(REQUEST_FACTORY)
            .build()
            .method(method)
            .uri(path);
    if (token != null) {
      request.header(HttpHeaders.AUTHORIZATION, "Bearer " + token);
    }
    headers.forEach(request::header);
    if (body != null) {
      request.contentType(MediaType.APPLICATION_JSON).body(body.getBytes(StandardCharsets.UTF_8));
    }
    return request.exchange((req, res) ->
        new Response(
            res.getStatusCode().value(), res.getHeaders(), res.getBody().readAllBytes(), json));
  }

  /** Creates a ledger through the API and returns account ids by code. */
  protected LedgerFixture createLedger(String adminToken, String currency) {
    Response created =
        post(
            "/v1/ledgers",
            adminToken,
            "{\"name\":\"ledger-" + UUID.randomUUID() + "\",\"currency\":\"" + currency + "\"}");
    if (created.status() != 201) {
      throw new IllegalStateException("Could not create ledger: " + created.text());
    }
    Map<String, UUID> accounts = new HashMap<>();
    created
        .json()
        .path("accounts")
        .forEach(
            a -> accounts.put(a.path("code").asString(), UUID.fromString(a.path("id").asString())));
    return new LedgerFixture(UUID.fromString(created.json().path("id").asString()), accounts);
  }

  public record LedgerFixture(UUID ledgerId, Map<String, UUID> accounts) {

    public UUID account(String code) {
      UUID id = accounts.get(code);
      if (id == null) {
        throw new IllegalArgumentException("No account " + code);
      }
      return id;
    }
  }

  /** A two-entry transfer body: debit {@code debit}, credit {@code credit}. */
  protected static String transfer(UUID debit, UUID credit, String amount, String currency) {
    return """
    {"description":"transfer","entries":[\
    {"accountId":"%s","direction":"DEBIT","amount":{"amount":"%s","currency":"%s"}},\
    {"accountId":"%s","direction":"CREDIT","amount":{"amount":"%s","currency":"%s"}}]}\
    """
        .formatted(debit, amount, currency, credit, amount, currency);
  }
}
