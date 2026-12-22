package com.ledgerline.api;

import com.ledgerline.api.ApiExceptionHandler.RequestValidationException;
import com.ledgerline.ledger.application.IdempotentOperation;
import com.ledgerline.ledger.application.OperationResult;
import com.ledgerline.ledger.application.ReversalService;
import com.ledgerline.ledger.application.StoredResponse;
import com.ledgerline.ledger.application.SubmissionOutcome;
import com.ledgerline.ledger.application.TransactionSubmissionService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionKind;
import com.ledgerline.security.ApiKeyPrincipal;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.enums.ParameterIn;
import io.swagger.v3.oas.annotations.headers.Header;
import io.swagger.v3.oas.annotations.media.Content;
import io.swagger.v3.oas.annotations.media.Schema;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.tags.Tag;
import java.util.List;
import java.util.Map;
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
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

@RestController
@Tag(name = "Transactions")
class TransactionController {

  private final TransactionSubmissionService submissions;
  private final ReversalService reversals;
  private final IdempotentEndpoint endpoint;
  private final ResourceLookup resources;
  private final MoneyFormat money;
  private final ApiViews views;
  private final JsonMapper json;

  TransactionController(
      TransactionSubmissionService submissions,
      ReversalService reversals,
      IdempotentEndpoint endpoint,
      ResourceLookup resources,
      MoneyFormat money,
      ApiViews views,
      JsonMapper json) {
    this.submissions = submissions;
    this.reversals = reversals;
    this.endpoint = endpoint;
    this.resources = resources;
    this.money = money;
    this.views = views;
    this.json = json;
  }

  @Operation(
      summary = "Post a balanced transaction",
      description =
          "Requires scope ledger:post and an Idempotency-Key. Repeating a request with the same"
              + " key and the same body returns the original status, body and Location"
              + " unchanged, with Idempotent-Replayed: true, and posts nothing. The same key with a"
              + " different body is rejected with 422 IDEMPOTENCY_KEY_REUSED. Only successful"
              + " requests consume a key: after a 4xx or 5xx the same key may be used again. The"
              + " effective time must fall in an open accounting period and may be at most a few"
              + " minutes in the future. kind may be STANDARD or ADJUSTMENT; an adjustment needs a"
              + " reason.")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = "Client-chosen key, 1 to 255 visible ASCII characters, unique per API key",
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @ApiResponse(
      responseCode = "201",
      description = "Posted, or replayed from an earlier identical request",
      headers = {
        @Header(
            name = IdempotentEndpoint.REPLAYED,
            description = "true when the response is a replay"),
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
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    LedgerId ledger = LedgerId.of(ledgerId);
    LedgerAccess.require(principal, ledger, "ledger");
    PostTransactionRequest request = endpoint.parse(body, PostTransactionRequest.class);
    requireMetadataSize(request);
    PostingCommand command = toCommand(ledger, request);
    SubmissionOutcome outcome =
        submissions.submit(
            PrincipalId.of(principal.keyId()),
            key,
            endpoint.fingerprint("/v1/ledgers/" + ledgerId + "/transactions", body),
            command,
            posted -> new StoredResponse(201, endpoint.write(views.transaction(posted))));
    return IdempotentEndpoint.respond(outcome);
  }

  @Operation(
      summary = "Reverse a posted transaction",
      description =
          "Requires scope ledger:post and an Idempotency-Key. Creates a REVERSAL transaction"
              + " that mirrors the original's posted entries with every direction flipped. A"
              + " transaction is reversed at most once (409 TRANSACTION_ALREADY_REVERSED); pending,"
              + " archived and reversal transactions are not reversible (422"
              + " TRANSACTION_NOT_REVERSIBLE). A reversal that would overdraw a no-negative account"
              + " is rejected with INSUFFICIENT_AVAILABLE_BALANCE.")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = "Client-chosen key, 1 to 255 visible ASCII characters, unique per API key",
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @ApiResponse(
      responseCode = "201",
      description = "Reversal posted, or replayed from an earlier identical request",
      headers = {
        @Header(
            name = IdempotentEndpoint.REPLAYED,
            description = "true when the response is a replay"),
        @Header(name = "Location", description = "URL of the reversal transaction")
      },
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = TransactionResponse.class)))
  @PostMapping(
      path = "/v1/transactions/{transactionId}/reversal",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<byte[]> reverse(
      @PathVariable UUID transactionId,
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody(required = false) JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    LedgerTransaction target = resources.transaction(principal, transactionId);
    JsonNode requestBody = endpoint.bodyOrEmpty(body);
    ReverseTransactionRequest request =
        endpoint.parse(requestBody, ReverseTransactionRequest.class);
    PrincipalId caller = PrincipalId.of(principal.keyId());
    return endpoint.submit(
        principal,
        key,
        target.ledgerId(),
        IdempotentOperation.REVERSE_TRANSACTION,
        "/v1/transactions/" + transactionId + "/reversal",
        requestBody,
        () -> {
          LedgerTransaction reversal =
              reversals.reverse(
                  caller,
                  TransactionId.of(transactionId),
                  request.description(),
                  request.effectiveAt());
          return new OperationResult(
              OperationResult.ResourceType.TRANSACTION,
              reversal.id().value(),
              reversal.id(),
              new StoredResponse(
                  201,
                  endpoint.write(views.transaction(reversal)),
                  "/v1/transactions/" + reversal.id()));
        });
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

  private void requireMetadataSize(PostTransactionRequest request) {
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
        request.metadata() == null ? null : json.writeValueAsString(request.metadata()),
        request.kind() == null ? TransactionKind.STANDARD : request.kind(),
        request.adjustsTransactionId() == null
            ? null
            : TransactionId.of(request.adjustsTransactionId()),
        request.reason());
  }
}
