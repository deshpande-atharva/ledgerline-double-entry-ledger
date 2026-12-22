package com.ledgerline.api;

import com.ledgerline.api.ApiExceptionHandler.RequestValidationException;
import com.ledgerline.ledger.application.StoredResponse;
import com.ledgerline.ledger.application.SubmissionOutcome;
import com.ledgerline.ledger.application.TransactionSubmissionService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.security.ApiKeyPrincipal;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.enums.ParameterIn;
import io.swagger.v3.oas.annotations.headers.Header;
import io.swagger.v3.oas.annotations.media.Content;
import io.swagger.v3.oas.annotations.media.Schema;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.ConstraintViolation;
import jakarta.validation.Validator;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.util.Comparator;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RestController;
import tools.jackson.core.JacksonException;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

@RestController
@Tag(name = "Transactions")
class TransactionController {

  static final String IDEMPOTENCY_KEY = "Idempotency-Key";
  static final String REPLAYED = "Idempotent-Replayed";

  private final TransactionSubmissionService submissions;
  private final ResourceLookup resources;
  private final MoneyFormat money;
  private final ApiViews views;
  private final JsonMapper json;
  private final Validator validator;

  TransactionController(
      TransactionSubmissionService submissions,
      ResourceLookup resources,
      MoneyFormat money,
      ApiViews views,
      JsonMapper json,
      Validator validator) {
    this.submissions = submissions;
    this.resources = resources;
    this.money = money;
    this.views = views;
    this.json = json;
    this.validator = validator;
  }

  @Operation(
      summary = "Post a balanced transaction",
      description =
          "Requires scope ledger:post and an Idempotency-Key. Repeating a request with the same"
              + " key and the same body returns the original status and body unchanged, with"
              + " Idempotent-Replayed: true, and posts nothing. The same key with a different"
              + " body is rejected with 422 IDEMPOTENCY_KEY_REUSED. Only successful postings"
              + " consume a key: after a 4xx or 5xx the same key may be used again.")
  @Parameter(
      name = IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = "Client-chosen key, 1 to 255 visible ASCII characters, unique per API key",
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @ApiResponse(
      responseCode = "201",
      description = "Posted, or replayed from an earlier identical request",
      headers = {
        @Header(name = REPLAYED, description = "true when the response is a replay"),
        @Header(name = "Location", description = "URL of the transaction")
      },
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = TransactionResponse.class)))
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/transactions",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<byte[]> post(
      @PathVariable UUID ledgerId,
      @Parameter(hidden = true) @RequestHeader(name = IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    if (idempotencyKey == null) {
      throw ApiException.badRequest(
          "IDEMPOTENCY_KEY_REQUIRED", "The Idempotency-Key header is required");
    }
    if (!IdempotencyKey.isValid(idempotencyKey)) {
      throw ApiException.badRequest(
          "INVALID_IDEMPOTENCY_KEY",
          "The Idempotency-Key must be 1 to 255 visible ASCII characters");
    }
    LedgerId ledger = LedgerId.of(ledgerId);
    LedgerAccess.require(principal, ledger, "ledger");
    PostTransactionRequest request = parse(body);
    PostingCommand command = toCommand(ledger, request);
    byte[] fingerprint =
        RequestFingerprint.of("POST", "/v1/ledgers/" + ledgerId + "/transactions", body, json);
    SubmissionOutcome outcome =
        submissions.submit(
            PrincipalId.of(principal.keyId()),
            new IdempotencyKey(idempotencyKey),
            fingerprint,
            command,
            posted -> new StoredResponse(201, json.writeValueAsString(views.transaction(posted))));
    return ResponseEntity.status(outcome.response().status())
        .location(URI.create("/v1/transactions/" + outcome.transactionId()))
        .header(REPLAYED, Boolean.toString(outcome.replayed()))
        .contentType(MediaType.APPLICATION_JSON)
        .body(outcome.response().body().getBytes(StandardCharsets.UTF_8));
  }

  @Operation(
      summary = "Get a transaction with its entries",
      description = "Requires scope ledger:read.")
  @GetMapping(
      path = "/v1/transactions/{transactionId}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  TransactionResponse get(
      @PathVariable UUID transactionId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    return views.transaction(resources.transaction(principal, transactionId));
  }

  private PostTransactionRequest parse(JsonNode body) {
    if (body == null || !body.isObject()) {
      throw ApiException.badRequest("MALFORMED_REQUEST", "The request body must be a JSON object");
    }
    PostTransactionRequest request;
    try {
      request = json.treeToValue(body, PostTransactionRequest.class);
    } catch (JacksonException e) {
      throw ApiException.badRequest(
          "MALFORMED_REQUEST",
          "The request body is not a valid transaction: " + e.getOriginalMessage());
    }
    Set<ConstraintViolation<PostTransactionRequest>> violations = validator.validate(request);
    if (!violations.isEmpty()) {
      throw new RequestValidationException(
          violations.stream()
              .sorted(Comparator.comparing(v -> v.getPropertyPath().toString()))
              .map(v -> Map.of("field", v.getPropertyPath().toString(), "message", v.getMessage()))
              .toList());
    }
    if (request.metadata() != null
        && json.writeValueAsBytes(request.metadata()).length
            > PostTransactionRequest.MAX_METADATA_BYTES) {
      throw new RequestValidationException(
          List.of(
              Map.of(
                  "field",
                  "metadata",
                  "message",
                  "must be at most " + PostTransactionRequest.MAX_METADATA_BYTES + " bytes")));
    }
    return request;
  }

  private PostingCommand toCommand(LedgerId ledger, PostTransactionRequest request) {
    List<EntryLine> lines =
        request.entries().stream()
            .map(e ->
                new EntryLine(AccountId.of(e.accountId()), e.direction(), money.parse(e.amount())))
            .toList();
    return new PostingCommand(
        ledger,
        request.description(),
        request.effectiveAt(),
        lines,
        request.externalReference(),
        request.metadata() == null ? null : json.writeValueAsString(request.metadata()));
  }
}
