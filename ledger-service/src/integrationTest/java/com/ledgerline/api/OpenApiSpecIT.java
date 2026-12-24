package com.ledgerline.api;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ApiIntegrationTest;
import com.ledgerline.security.Scope;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import org.junit.jupiter.api.Test;

/**
 * The OpenAPI document served by the application must equal the committed {@code
 * docs/api/openapi.yaml}. Run with {@code -PupdateOpenApiSpec=true} to rewrite the committed file
 * after an intended API change; the test still fails in that run so the change is noticed.
 */
class OpenApiSpecIT extends ApiIntegrationTest {

  private static final Path COMMITTED = Path.of(requiredProperty("ledgerline.openapi.spec"));
  private static final boolean UPDATE = Boolean.getBoolean("ledgerline.openapi.update");

  @Test
  void servedSpecificationMatchesTheCommittedFile() throws IOException {
    Response served = get("/v3/api-docs.yaml", issueKey(Scope.LEDGER_READ));
    assertThat(served.status()).isEqualTo(200);
    String live = normalize(served.text());

    String committed =
        Files.exists(COMMITTED)
            ? normalize(Files.readString(COMMITTED, StandardCharsets.UTF_8))
            : "";
    if (UPDATE && !live.equals(committed)) {
      Files.createDirectories(COMMITTED.getParent());
      Files.writeString(COMMITTED, live, StandardCharsets.UTF_8);
    }

    assertThat(committed)
        .as(
            "%s is out of date; rerun with -PupdateOpenApiSpec=true and commit the result",
            COMMITTED)
        .isEqualTo(live);
  }

  @Test
  void specificationDocumentsTheContract() {
    String spec = get("/v3/api-docs.yaml", issueKey(Scope.LEDGER_READ)).text();

    assertThat(spec)
        .contains("Idempotency-Key")
        .contains("Idempotent-Replayed")
        .contains("application/problem+json")
        .contains("bearerFormat")
        .contains("/v1/ledgers/{ledgerId}/transactions")
        .contains("/v1/verification-runs/{runId}")
        .contains("pattern:");
  }

  @Test
  void everyFinanciallyEffectiveOperationRequiresAnIdempotencyKey() {
    tools.jackson.databind.JsonNode paths =
        get("/v3/api-docs", issueKey(Scope.LEDGER_READ)).json().path("paths");

    for (String path :
        java.util.List.of(
            "/v1/ledgers/{ledgerId}/transactions",
            "/v1/transactions/{transactionId}/reversal",
            "/v1/ledgers/{ledgerId}/holds",
            "/v1/holds/{holdId}/capture",
            "/v1/holds/{holdId}/release",
            "/v1/ledgers/{ledgerId}/fx-conversions",
            "/v1/payments",
            "/v1/payments/{paymentId}/capture",
            "/v1/payments/{paymentId}/cancel")) {
      tools.jackson.databind.JsonNode post = paths.path(path).path("post");
      assertThat(post.isMissingNode()).as(path).isFalse();
      assertThat(post.path("parameters").valueStream())
          .as(path)
          .anySatisfy(p -> {
            assertThat(p.path("name").asString()).isEqualTo("Idempotency-Key");
            assertThat(p.path("in").asString()).isEqualTo("header");
            assertThat(p.path("required").asBoolean()).isTrue();
          });
      assertThat(post.path("responses").has("409") || post.path("responses").has("422"))
          .as(path)
          .isTrue();
    }
    for (String path :
        java.util.List.of(
            "/v1/ledgers/{ledgerId}/accounts",
            "/v1/processor-integrations",
            "/v1/ledgers/{ledgerId}/periods",
            "/v1/periods/{periodId}/close",
            "/v1/ledgers/{ledgerId}/merchants",
            "/v1/ledgers/{ledgerId}/processors",
            "/v1/ledgers/{ledgerId}/balance-rebuilds",
            "/v1/admin/projections/merchant-activity/rebuilds",
            "/v1/admin/dead-letter-replays")) {
      assertThat(paths.path(path).path("post").path("parameters").valueStream())
          .as(path)
          .noneSatisfy(p -> assertThat(p.path("name").asString()).isEqualTo("Idempotency-Key"));
    }
  }

  @Test
  void specificationRequiresAuthentication() {
    assertThat(get("/v3/api-docs.yaml", null).status()).isEqualTo(401);
  }

  private static String normalize(String text) {
    String unix = text.replace("\r\n", "\n");
    return unix.endsWith("\n") ? unix : unix + "\n";
  }

  private static String requiredProperty(String name) {
    String value = System.getProperty(name);
    if (value == null || value.isBlank()) {
      throw new IllegalStateException("System property " + name + " is not set");
    }
    return value;
  }
}
