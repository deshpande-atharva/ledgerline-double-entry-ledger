package com.ledgerline.api;

import com.ledgerline.api.ApiExceptionHandler.RequestValidationException;
import com.ledgerline.ledger.application.IdempotentOperation;
import com.ledgerline.ledger.application.IdempotentRequest;
import com.ledgerline.ledger.application.IdempotentSubmissions;
import com.ledgerline.ledger.application.OperationResult;
import com.ledgerline.ledger.application.SubmissionOutcome;
import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.security.ApiKeyPrincipal;
import jakarta.validation.ConstraintViolation;
import jakarta.validation.Validator;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.util.Comparator;
import java.util.Map;
import java.util.Set;
import java.util.function.Supplier;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.stereotype.Component;
import tools.jackson.core.JacksonException;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

/**
 * Shared handling of endpoints that require an Idempotency-Key: header validation, strict parsing
 * of the JSON body, the request fingerprint, and the response, which a replay reproduces exactly:
 * status, body and Location, plus {@code Idempotent-Replayed: true}.
 */
@Component
class IdempotentEndpoint {

  static final String IDEMPOTENCY_KEY = "Idempotency-Key";
  static final String REPLAYED = "Idempotent-Replayed";

  private final IdempotentSubmissions submissions;
  private final JsonMapper json;
  private final Validator validator;

  IdempotentEndpoint(IdempotentSubmissions submissions, JsonMapper json, Validator validator) {
    this.submissions = submissions;
    this.json = json;
    this.validator = validator;
  }

  IdempotencyKey key(String header) {
    if (header == null) {
      throw ApiException.badRequest(
          "IDEMPOTENCY_KEY_REQUIRED", "The Idempotency-Key header is required");
    }
    if (!IdempotencyKey.isValid(header)) {
      throw ApiException.badRequest(
          "INVALID_IDEMPOTENCY_KEY",
          "The Idempotency-Key must be 1 to 255 visible ASCII characters");
    }
    return new IdempotencyKey(header);
  }

  /** The body, or an empty object for an endpoint whose body is optional and was omitted. */
  JsonNode bodyOrEmpty(JsonNode body) {
    return body == null ? json.createObjectNode() : body;
  }

  /** Converts the body to {@code type}, rejecting unknown properties, then validates it. */
  <T> T parse(JsonNode body, Class<T> type) {
    if (body == null || !body.isObject()) {
      throw ApiException.badRequest("MALFORMED_REQUEST", "The request body must be a JSON object");
    }
    T request;
    try {
      request = json.treeToValue(body, type);
    } catch (JacksonException e) {
      throw ApiException.badRequest(
          "MALFORMED_REQUEST", "The request body is not valid: " + e.getOriginalMessage());
    }
    Set<ConstraintViolation<T>> violations = validator.validate(request);
    if (!violations.isEmpty()) {
      throw new RequestValidationException(
          violations.stream()
              .sorted(Comparator.comparing(v -> v.getPropertyPath().toString()))
              .map(v -> Map.of("field", v.getPropertyPath().toString(), "message", v.getMessage()))
              .toList());
    }
    return request;
  }

  byte[] fingerprint(String path, JsonNode body) {
    return RequestFingerprint.of("POST", path, body, json);
  }

  String write(Object view) {
    return json.writeValueAsString(view);
  }

  /** Performs the operation at most once for the key and renders the (possibly replayed) result. */
  ResponseEntity<byte[]> submit(
      ApiKeyPrincipal principal,
      IdempotencyKey key,
      LedgerId ledgerId,
      IdempotentOperation operation,
      String path,
      JsonNode body,
      Supplier<OperationResult> action) {
    SubmissionOutcome outcome =
        submissions.submit(
            new IdempotentRequest(
                PrincipalId.of(principal.keyId()),
                key,
                ledgerId,
                operation,
                fingerprint(path, body)),
            action);
    return respond(outcome);
  }

  static ResponseEntity<byte[]> respond(SubmissionOutcome outcome) {
    return ResponseEntity.status(outcome.response().status())
        .location(URI.create(outcome.response().location()))
        .header(REPLAYED, Boolean.toString(outcome.replayed()))
        .contentType(MediaType.APPLICATION_JSON)
        .body(outcome.response().body().getBytes(StandardCharsets.UTF_8));
  }
}
