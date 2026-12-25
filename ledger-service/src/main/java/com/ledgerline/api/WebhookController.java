package com.ledgerline.api;

import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.security.ApiKeyPrincipal;
import com.ledgerline.webhooks.application.WebhookAdminService;
import com.ledgerline.webhooks.application.WebhookAdminService.EndpointChange;
import com.ledgerline.webhooks.application.WebhookAdminService.Rendered;
import com.ledgerline.webhooks.application.WebhookAdminService.Submission;
import com.ledgerline.webhooks.domain.DeliveryAttempt;
import com.ledgerline.webhooks.domain.DeliveryCursor;
import com.ledgerline.webhooks.domain.DeliveryStatus;
import com.ledgerline.webhooks.domain.EndpointStatus;
import com.ledgerline.webhooks.domain.WebhookDelivery;
import com.ledgerline.webhooks.domain.WebhookEndpoint;
import com.ledgerline.webhooks.domain.WebhookEventType;
import com.ledgerline.webhooks.domain.WebhookSecret;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.Base64;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import java.util.function.Function;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PatchMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;
import tools.jackson.databind.JsonNode;

@RestController
@Tag(name = "Webhooks")
class WebhookController {

  private static final int DEFAULT_PAGE_SIZE = 50;
  private static final int MAX_PAGE_SIZE = 200;
  private static final String CURSOR_PREFIX = "wd1:";

  private final WebhookAdminService webhooks;
  private final IdempotentEndpoint endpoint;

  WebhookController(WebhookAdminService webhooks, IdempotentEndpoint endpoint) {
    this.webhooks = webhooks;
    this.endpoint = endpoint;
  }

  @Operation(
      summary = "Register a webhook endpoint for a merchant",
      description =
          "Requires scope ledger:admin and an Idempotency-Key. The URL must use https and its"
              + " host must resolve only to public addresses (422 WEBHOOK_URL_NOT_ALLOWED"
              + " otherwise). The response carries the endpoint's signing secret, once: a replay"
              + " of the request returns the endpoint without it. Webhooks are signed as described"
              + " in docs/api/WEBHOOKS.md.")
  @PostMapping(
      path = "/v1/merchants/{merchantId}/webhook-endpoints",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<CreatedWebhookEndpointResponse> createWebhookEndpoint(
      @PathVariable UUID merchantId,
      @Parameter(description = "1 to 255 visible ASCII characters, unique per API key")
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    CreateWebhookEndpointRequest request = endpoint.parse(body, CreateWebhookEndpointRequest.class);
    UUID ledger =
        webhooks.merchantLedger(merchantId).orElseThrow(() -> ApiException.notFound("merchant"));
    LedgerAccess.require(principal, LedgerId.of(ledger), "merchant");
    String path = "/v1/merchants/" + merchantId + "/webhook-endpoints";
    Submission<WebhookAdminService.NewEndpoint> submission =
        webhooks.createEndpoint(
            principal.keyId(),
            key.value(),
            endpoint.fingerprint(path, body),
            merchantId,
            request.url(),
            request.enabledEvents(),
            created ->
                rendered(
                    HttpStatus.CREATED,
                    "/v1/webhook-endpoints/" + created.endpoint().id(),
                    created.endpoint().id(),
                    new CreatedWebhookEndpointResponse(
                        view(created.endpoint(), List.of(created.secret())), null)));
    return respond(
        submission,
        created ->
            new CreatedWebhookEndpointResponse(
                view(created.endpoint(), List.of(created.secret())), created.plaintextSecret()));
  }

  @Operation(
      summary = "List a merchant's webhook endpoints",
      description = "Requires scope ledger:read. Secret values are never returned.")
  @GetMapping(
      path = "/v1/merchants/{merchantId}/webhook-endpoints",
      produces = MediaType.APPLICATION_JSON_VALUE)
  WebhookEndpointListResponse listWebhookEndpoints(
      @PathVariable UUID merchantId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    requireMerchant(principal, merchantId);
    return new WebhookEndpointListResponse(
        merchantId,
        webhooks.endpoints(merchantId).stream()
            .map(e -> view(e, webhooks.secrets(e.id())))
            .toList());
  }

  @Operation(
      summary = "Get a webhook endpoint",
      description = "Requires scope ledger:read. Secret values are never returned.")
  @GetMapping(
      path = "/v1/webhook-endpoints/{endpointId}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  WebhookEndpointResponse getWebhookEndpoint(
      @PathVariable UUID endpointId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    WebhookEndpoint found = requireEndpoint(principal, endpointId);
    return view(found, webhooks.secrets(endpointId));
  }

  @Operation(
      summary = "Change a webhook endpoint",
      description =
          "Requires scope ledger:admin. A new URL is checked like a new registration. Disabling"
              + " cancels the endpoint's pending deliveries; enabling it again does not restore"
              + " them, but each can be redelivered.")
  @PatchMapping(
      path = "/v1/webhook-endpoints/{endpointId}",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  WebhookEndpointResponse updateWebhookEndpoint(
      @PathVariable UUID endpointId,
      @Valid @RequestBody UpdateWebhookEndpointRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    requireEndpoint(principal, endpointId);
    WebhookEndpoint updated =
        webhooks.updateEndpoint(
            principal.keyId(),
            endpointId,
            new EndpointChange(
                Optional.ofNullable(request.url()),
                Optional.ofNullable(request.enabledEvents()),
                Optional.ofNullable(request.status()).map(EndpointStatus::valueOf)));
    return view(updated, webhooks.secrets(endpointId));
  }

  @Operation(
      summary = "Rotate a webhook endpoint's signing secret",
      description =
          "Requires scope ledger:admin and an Idempotency-Key. Creates a new signing secret; the"
              + " previous one keeps signing alongside it until its retiresAt (24 hours by"
              + " default), so receivers can switch without missing a webhook. The new secret is"
              + " returned only in the first response.")
  @PostMapping(
      path = "/v1/webhook-endpoints/{endpointId}/secret-rotations",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<SecretRotationResponse> rotateWebhookSecret(
      @PathVariable UUID endpointId,
      @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody(required = false) JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    JsonNode requestBody = endpoint.bodyOrEmpty(body);
    if (!requestBody.isObject() || !requestBody.isEmpty()) {
      throw ApiException.badRequest(
          "MALFORMED_REQUEST", "a secret rotation takes an empty JSON object or no body");
    }
    requireEndpoint(principal, endpointId);
    String path = "/v1/webhook-endpoints/" + endpointId + "/secret-rotations";
    Submission<WebhookAdminService.Rotation> submission =
        webhooks.rotateSecret(
            principal.keyId(),
            key.value(),
            endpoint.fingerprint(path, requestBody),
            endpointId,
            rotation ->
                rendered(
                    HttpStatus.CREATED,
                    "/v1/webhook-endpoints/" + endpointId,
                    rotation.secret().id(),
                    rotationView(rotation, null)));
    return respond(submission, rotation -> rotationView(rotation, rotation.plaintextSecret()));
  }

  @Operation(
      summary = "Send a test webhook",
      description =
          "Requires scope ledger:admin. Queues a webhook.ping delivery to the endpoint, which must"
              + " be enabled; it is signed and retried like any other delivery.")
  @PostMapping(
      path = "/v1/webhook-endpoints/{endpointId}/test",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<WebhookDeliveryResponse> sendWebhookTest(
      @PathVariable UUID endpointId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    requireEndpoint(principal, endpointId);
    WebhookDelivery delivery = webhooks.sendTest(endpointId);
    return ResponseEntity.accepted()
        .location(URI.create("/v1/webhook-deliveries/" + delivery.id()))
        .body(view(delivery, null));
  }

  @Operation(
      summary = "List a merchant's webhook deliveries",
      description =
          "Requires scope ledger:read. Newest first. Keyset pagination: pass nextCursor as"
              + " cursor. Attempts are listed on the single-delivery view.")
  @GetMapping(
      path = "/v1/merchants/{merchantId}/webhook-deliveries",
      produces = MediaType.APPLICATION_JSON_VALUE)
  WebhookDeliveryListResponse listWebhookDeliveries(
      @PathVariable UUID merchantId,
      @Parameter(description = "PENDING, DELIVERING, SUCCEEDED, FAILED or CANCELED")
          @RequestParam(required = false)
          String status,
      @Parameter(description = "Public event type, for example payment.captured")
          @RequestParam(required = false)
          String eventType,
      @Parameter(description = "Opaque cursor from a previous page") @RequestParam(required = false)
          String cursor,
      @Parameter(description = "Page size, 1 to 200") @RequestParam(required = false) Integer limit,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    requireMerchant(principal, merchantId);
    int size = limit == null ? DEFAULT_PAGE_SIZE : limit;
    if (size < 1 || size > MAX_PAGE_SIZE) {
      throw ApiException.badRequest(
          "INVALID_PARAMETER", "limit must be between 1 and " + MAX_PAGE_SIZE);
    }
    Optional<DeliveryStatus> statusFilter = Optional.ofNullable(status).map(this::status);
    Optional<WebhookEventType> typeFilter =
        Optional.ofNullable(eventType)
            .map(t ->
                WebhookEventType.fromWireName(t)
                    .orElseThrow(
                        () -> ApiException.badRequest("INVALID_PARAMETER", "unknown event type")));
    Optional<DeliveryCursor> after =
        Optional.ofNullable(cursor).map(c -> decodeCursor(c, merchantId));
    List<WebhookDelivery> page =
        webhooks.deliveries(merchantId, statusFilter, typeFilter, after, size + 1);
    List<WebhookDelivery> items = page.size() > size ? page.subList(0, size) : page;
    String next =
        page.size() > size
            ? encodeCursor(
                merchantId, new DeliveryCursor(items.getLast().createdAt(), items.getLast().id()))
            : null;
    return new WebhookDeliveryListResponse(
        merchantId, items.stream().map(d -> view(d, null)).toList(), next);
  }

  @Operation(
      summary = "Get a webhook delivery with its attempts",
      description = "Requires scope ledger:read.")
  @GetMapping(
      path = "/v1/webhook-deliveries/{deliveryId}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  WebhookDeliveryResponse getWebhookDelivery(
      @PathVariable UUID deliveryId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    WebhookDelivery delivery = requireDelivery(principal, deliveryId);
    return view(delivery, webhooks.attempts(deliveryId));
  }

  @Operation(
      summary = "Redeliver a failed or canceled webhook",
      description =
          "Requires scope ledger:admin and an Idempotency-Key. Restarts the delivery with a new"
              + " attempt cycle, keeping its history and its exact body. The endpoint must be"
              + " enabled (409 WEBHOOK_ENDPOINT_DISABLED); a delivery that is not FAILED or"
              + " CANCELED is rejected with 409 WEBHOOK_DELIVERY_NOT_REDELIVERABLE.")
  @PostMapping(
      path = "/v1/webhook-deliveries/{deliveryId}/redeliveries",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<WebhookDeliveryResponse> redeliverWebhook(
      @PathVariable UUID deliveryId,
      @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody(required = false) JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    JsonNode requestBody = endpoint.bodyOrEmpty(body);
    if (!requestBody.isObject() || !requestBody.isEmpty()) {
      throw ApiException.badRequest(
          "MALFORMED_REQUEST", "a redelivery takes an empty JSON object or no body");
    }
    requireDelivery(principal, deliveryId);
    String path = "/v1/webhook-deliveries/" + deliveryId + "/redeliveries";
    Submission<WebhookDelivery> submission =
        webhooks.redeliver(
            principal.keyId(),
            key.value(),
            endpoint.fingerprint(path, requestBody),
            deliveryId,
            delivery ->
                rendered(
                    HttpStatus.ACCEPTED,
                    "/v1/webhook-deliveries/" + deliveryId,
                    deliveryId,
                    view(delivery, null)));
    return respond(submission, delivery -> view(delivery, null));
  }

  private Rendered rendered(HttpStatus status, String location, UUID resource, Object view) {
    return new Rendered(status.value(), location, resource, endpoint.write(view));
  }

  @SuppressWarnings("unchecked")
  private <T, V> ResponseEntity<V> respond(Submission<T> submission, Function<T, V> fresh) {
    Rendered stored = submission.response();
    ResponseEntity.BodyBuilder builder =
        ResponseEntity.status(stored.status())
            .location(URI.create(stored.location()))
            .header(IdempotentEndpoint.REPLAYED, Boolean.toString(submission.replayed()))
            .contentType(MediaType.APPLICATION_JSON);
    byte[] body =
        submission
            .result()
            .map(r -> endpoint.write(fresh.apply(r)))
            .orElse(stored.body())
            .getBytes(StandardCharsets.UTF_8);
    return (ResponseEntity<V>) (ResponseEntity<?>) builder.body(body);
  }

  private void requireMerchant(ApiKeyPrincipal principal, UUID merchantId) {
    UUID ledger =
        webhooks.merchantLedger(merchantId).orElseThrow(() -> ApiException.notFound("merchant"));
    LedgerAccess.require(principal, LedgerId.of(ledger), "merchant");
  }

  private WebhookEndpoint requireEndpoint(ApiKeyPrincipal principal, UUID endpointId) {
    WebhookEndpoint found =
        webhooks.endpoint(endpointId).orElseThrow(() -> ApiException.notFound("webhook endpoint"));
    LedgerAccess.require(principal, LedgerId.of(found.ledgerId()), "webhook endpoint");
    return found;
  }

  private WebhookDelivery requireDelivery(ApiKeyPrincipal principal, UUID deliveryId) {
    WebhookDelivery delivery =
        webhooks.delivery(deliveryId).orElseThrow(() -> ApiException.notFound("webhook delivery"));
    UUID ledger =
        webhooks
            .endpointLedger(delivery.endpointId())
            .orElseThrow(() -> ApiException.notFound("webhook delivery"));
    LedgerAccess.require(principal, LedgerId.of(ledger), "webhook delivery");
    return delivery;
  }

  private DeliveryStatus status(String value) {
    try {
      return DeliveryStatus.valueOf(value);
    } catch (IllegalArgumentException e) {
      throw ApiException.badRequest("INVALID_PARAMETER", "unknown delivery status");
    }
  }

  private static WebhookEndpointResponse view(WebhookEndpoint e, List<WebhookSecret> secrets) {
    return new WebhookEndpointResponse(
        e.id(),
        e.merchantId(),
        e.ledgerId(),
        e.url(),
        e.enabledEvents().stream().map(WebhookEventType::wireName).toList(),
        e.status().name(),
        e.disabledReason().map(Enum::name).orElse(null),
        secrets.stream().map(WebhookController::secretView).toList(),
        e.createdAt(),
        e.updatedAt());
  }

  private static WebhookEndpointResponse.SecretView secretView(WebhookSecret s) {
    return new WebhookEndpointResponse.SecretView(
        s.id(), s.status().name(), s.retiresAt().orElse(null), s.createdAt());
  }

  private static SecretRotationResponse rotationView(
      WebhookAdminService.Rotation rotation, String plaintext) {
    return new SecretRotationResponse(
        rotation.endpoint().id(),
        rotation.secret().id(),
        rotation.secrets().stream().map(WebhookController::secretView).toList(),
        plaintext);
  }

  private static WebhookDeliveryResponse view(WebhookDelivery d, List<DeliveryAttempt> attempts) {
    return new WebhookDeliveryResponse(
        d.id(),
        d.endpointId(),
        d.eventId(),
        d.eventType().wireName(),
        d.status().name(),
        d.attemptCount(),
        d.cycleAttempts(),
        d.maxAttempts(),
        d.redeliveries(),
        d.nextAttemptAt().orElse(null),
        d.leaseUntil().orElse(null),
        d.lastHttpStatus().orElse(null),
        d.lastErrorClass().orElse(null),
        d.createdAt(),
        d.completedAt().orElse(null),
        d.payload(),
        attempts == null
            ? null
            : attempts.stream()
                .map(a ->
                    new WebhookDeliveryResponse.AttemptView(
                        a.attemptNo(),
                        a.startedAt(),
                        a.finishedAt().orElse(null),
                        a.httpStatus().orElse(null),
                        a.latencyMs().orElse(null),
                        a.errorClass().orElse(null),
                        a.responseExcerpt().orElse(null),
                        a.signedWith()))
                .toList());
  }

  private static String encodeCursor(UUID merchantId, DeliveryCursor cursor) {
    String raw = merchantId + "|" + cursor.createdAt() + "|" + cursor.id();
    return CURSOR_PREFIX
        + Base64.getUrlEncoder()
            .withoutPadding()
            .encodeToString(raw.getBytes(StandardCharsets.UTF_8));
  }

  private static DeliveryCursor decodeCursor(String cursor, UUID merchantId) {
    try {
      if (!cursor.startsWith(CURSOR_PREFIX)) {
        throw new IllegalArgumentException();
      }
      String raw =
          new String(
              Base64.getUrlDecoder().decode(cursor.substring(CURSOR_PREFIX.length())),
              StandardCharsets.UTF_8);
      String[] parts = raw.split("\\|");
      if (parts.length != 3 || !UUID.fromString(parts[0]).equals(merchantId)) {
        throw new IllegalArgumentException();
      }
      return new DeliveryCursor(Instant.parse(parts[1]), UUID.fromString(parts[2]));
    } catch (RuntimeException e) {
      throw ApiException.badRequest("INVALID_CURSOR", "the cursor is not valid for this listing");
    }
  }
}
