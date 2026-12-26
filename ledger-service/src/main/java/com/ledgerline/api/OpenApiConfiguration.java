package com.ledgerline.api;

import com.ledgerline.webhooks.domain.WebhookEventType;
import com.ledgerline.webhooks.domain.WebhookSignature;
import io.swagger.v3.core.converter.AnnotatedType;
import io.swagger.v3.core.converter.ModelConverters;
import io.swagger.v3.oas.models.Components;
import io.swagger.v3.oas.models.OpenAPI;
import io.swagger.v3.oas.models.Operation;
import io.swagger.v3.oas.models.PathItem;
import io.swagger.v3.oas.models.info.Info;
import io.swagger.v3.oas.models.info.License;
import io.swagger.v3.oas.models.media.ArraySchema;
import io.swagger.v3.oas.models.media.Content;
import io.swagger.v3.oas.models.media.IntegerSchema;
import io.swagger.v3.oas.models.media.MediaType;
import io.swagger.v3.oas.models.media.ObjectSchema;
import io.swagger.v3.oas.models.media.Schema;
import io.swagger.v3.oas.models.media.StringSchema;
import io.swagger.v3.oas.models.parameters.Parameter;
import io.swagger.v3.oas.models.responses.ApiResponse;
import io.swagger.v3.oas.models.responses.ApiResponses;
import io.swagger.v3.oas.models.security.SecurityRequirement;
import io.swagger.v3.oas.models.security.SecurityScheme;
import io.swagger.v3.oas.models.servers.Server;
import java.util.List;
import java.util.Map;
import org.springdoc.core.customizers.OpenApiCustomizer;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;

@Configuration(proxyBeanMethods = false)
class OpenApiConfiguration {

  static final String API_KEY_SCHEME = "apiKey";
  private static final String PROBLEM = "Problem";
  private static final String PROBLEM_JSON = "application/problem+json";
  private static final String WEBHOOK_EVENT = "WebhookEvent";

  @Bean
  OpenAPI ledgerlineOpenApi() {
    return new OpenAPI()
        .info(
            new Info()
                .title("Ledgerline API")
                .version("v1")
                .description(
                    "Double-entry ledger API. Money amounts are decimal strings in major units with"
                        + " an ISO 4217 currency code; JSON numbers are rejected for amounts."
                        + " Errors are RFC 9457 problem details with a stable code property.")
                .license(new License().name("Apache-2.0").identifier("Apache-2.0")))
        .servers(List.of(new Server().url("http://localhost:8080").description("Local")))
        .components(
            new Components()
                .addSecuritySchemes(
                    API_KEY_SCHEME,
                    new SecurityScheme()
                        .type(SecurityScheme.Type.HTTP)
                        .scheme("bearer")
                        .bearerFormat("ll_<keyId>_<secret>")
                        .description("API key token, sent as Authorization: Bearer <token>"))
                .addSchemas(PROBLEM, problemSchema()))
        .addSecurityItem(new SecurityRequirement().addList(API_KEY_SCHEME));
  }

  @Bean
  OpenApiCustomizer problemResponses() {
    return openApi ->
        openApi
            .getPaths()
            .values()
            .forEach(path ->
                path.readOperations()
                    .forEach(operation -> {
                      if (operation.getResponses().containsKey("201")) {
                        operation.getResponses().remove("200");
                      }
                      Map<String, String> errors =
                          Map.of(
                              "400", "Malformed or invalid request",
                              "401", "Missing, malformed, unknown or revoked API key",
                              "403", "The API key lacks the required scope",
                              "404", "Not found, or outside the API key's ledger",
                              "409", "Conflicts with the current state of the resource",
                              "422", "A ledger rule rejected the request",
                              "503", "Transient lock failures persisted after retries");
                      boolean unauthenticated =
                          operation.getSecurity() != null && operation.getSecurity().isEmpty();
                      errors.entrySet().stream()
                          .sorted(Map.Entry.comparingByKey())
                          .filter(e -> !(unauthenticated && e.getKey().equals("403")))
                          .forEach(e -> {
                            ApiResponse declared = operation.getResponses().get(e.getKey());
                            String description =
                                declared != null && declared.getDescription() != null
                                    ? declared.getDescription()
                                    : e.getValue();
                            operation
                                .getResponses()
                                .addApiResponse(e.getKey(), problemResponse(description));
                          });
                      ApiResponse tooLarge = operation.getResponses().get("413");
                      if (tooLarge != null) {
                        operation
                            .getResponses()
                            .addApiResponse("413", problemResponse(tooLarge.getDescription()));
                      }
                    }));
  }

  @Bean
  JsonTreeModelConverter jsonTreeModelConverter() {
    return new JsonTreeModelConverter();
  }

  /**
   * Endpoints that require an Idempotency-Key read their body as a JSON tree, so that the
   * fingerprint covers exactly what was sent; the documented schema is the request record each body
   * is validated against.
   */
  @Bean
  OpenApiCustomizer idempotentRequestSchemas() {
    Map<String, Class<?>> bodies =
        Map.of(
            "/v1/ledgers/{ledgerId}/transactions", PostTransactionRequest.class,
            "/v1/transactions/{transactionId}/reversal", ReverseTransactionRequest.class,
            "/v1/ledgers/{ledgerId}/holds", AuthorizeHoldRequest.class,
            "/v1/holds/{holdId}/capture", CaptureHoldRequest.class,
            "/v1/holds/{holdId}/release", ReleaseHoldRequest.class,
            "/v1/merchants/{merchantId}/webhook-endpoints", CreateWebhookEndpointRequest.class);
    return openApi -> {
      ModelConverters converters = new ModelConverters(true);
      converters.addConverter(new JsonTreeModelConverter());
      bodies.forEach((path, type) -> {
        converters.readAll(new AnnotatedType(type)).forEach(openApi.getComponents()::addSchemas);
        Schema<?> reference = new Schema<>().$ref("#/components/schemas/" + type.getSimpleName());
        Operation post = openApi.getPaths().get(path).getPost();
        if (post.getRequestBody() == null) {
          post.setRequestBody(new io.swagger.v3.oas.models.parameters.RequestBody());
        }
        post.getRequestBody()
            .content(
                new Content()
                    .addMediaType(
                        org.springframework.http.MediaType.APPLICATION_JSON_VALUE,
                        new MediaType().schema(reference)));
      });
    };
  }

  /**
   * Outbound webhooks, in the OpenAPI 3.1 webhooks section. The envelope is described here; the
   * full payload contract is the JSON Schema set under docs/api/webhooks/.
   */
  @Bean
  OpenApiCustomizer outboundWebhooks() {
    return openApi -> {
      openApi.getComponents().addSchemas(WEBHOOK_EVENT, webhookEventSchema());
      for (WebhookEventType type : WebhookEventType.values()) {
        Operation post =
            new Operation()
                .operationId("webhook_" + type.wireName().replace('.', '_'))
                .summary("Webhook " + type.wireName())
                .description(
                    "Sent at least once to every enabled endpoint subscribed to "
                        + type.wireName()
                        + ". Receivers verify Ledgerline-Signature, deduplicate by the event id"
                        + " and must not rely on delivery order. See docs/api/WEBHOOKS.md.")
                .addParametersItem(
                    header(
                        WebhookSignature.HEADER,
                        "t=<unix seconds>,v1=<hex HMAC-SHA256 of t.body>, one v1 per signing"
                            + " secret during a rotation"))
                .addParametersItem(header("Ledgerline-Event-Id", "The event id, also in the body"))
                .addParametersItem(header("Ledgerline-Delivery-Id", "The delivery id"))
                .addParametersItem(header("Ledgerline-Event-Type", type.wireName()))
                .requestBody(
                    new io.swagger.v3.oas.models.parameters.RequestBody()
                        .required(true)
                        .content(
                            new Content()
                                .addMediaType(
                                    org.springframework.http.MediaType.APPLICATION_JSON_VALUE,
                                    new MediaType()
                                        .schema(
                                            new Schema<>()
                                                .$ref("#/components/schemas/" + WEBHOOK_EVENT)))))
                .responses(
                    new ApiResponses()
                        .addApiResponse(
                            "2XX",
                            new ApiResponse().description("Accepted; the delivery succeeded"))
                        .addApiResponse(
                            "410",
                            new ApiResponse()
                                .description("Gone; the endpoint is disabled and not retried"))
                        .addApiResponse(
                            "default",
                            new ApiResponse()
                                .description(
                                    "Any other status, a redirect, a timeout or a connection"
                                        + " failure; the delivery is retried")));
        post.setSecurity(List.of());
        openApi.addWebhooks(type.wireName(), new PathItem().post(post));
      }
    };
  }

  private static Parameter header(String name, String description) {
    return new Parameter()
        .in("header")
        .name(name)
        .required(true)
        .description(description)
        .schema(new StringSchema());
  }

  private static Schema<?> webhookEventSchema() {
    return new ObjectSchema()
        .description(
            "Webhook body. data.object is the merchant-facing payment, refund or payout"
                + " snapshot; its fields are specified by the JSON Schemas in docs/api/webhooks/.")
        .addProperty("id", new StringSchema().format("uuid").description("Event id"))
        .addProperty("type", new StringSchema().description("Event type"))
        .addProperty("api_version", new StringSchema().description("Payload version"))
        .addProperty("created", new StringSchema().format("date-time").description("RFC 3339, UTC"))
        .addProperty(
            "aggregate_version",
            new IntegerSchema()
                .format("int64")
                .description(
                    "Increases with every change of the payment or payout; use it to discard"
                        + " stale events"))
        .addProperty("data", new ObjectSchema().addProperty("object", new ObjectSchema()))
        .required(List.of("id", "type", "api_version", "created", "aggregate_version", "data"));
  }

  private static ApiResponse problemResponse(String description) {
    return new ApiResponse()
        .description(description)
        .content(
            new Content()
                .addMediaType(
                    PROBLEM_JSON,
                    new MediaType()
                        .schema(new Schema<>().$ref("#/components/schemas/" + PROBLEM))));
  }

  private static Schema<?> problemSchema() {
    return new ObjectSchema()
        .description("RFC 9457 problem details")
        .addProperty("type", new StringSchema().format("uri"))
        .addProperty("title", new StringSchema())
        .addProperty("status", new IntegerSchema())
        .addProperty("detail", new StringSchema())
        .addProperty("instance", new StringSchema().format("uri"))
        .addProperty(
            "code",
            new StringSchema()
                .description(
                    "Stable error code, for example UNBALANCED, INSUFFICIENT_AVAILABLE_BALANCE,"
                        + " IDEMPOTENCY_KEY_REUSED, VALIDATION_FAILED"))
        .addProperty("errors", new ArraySchema().items(new ObjectSchema()));
  }
}
