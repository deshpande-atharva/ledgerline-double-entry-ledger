package com.ledgerline.api;

import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.ledger.application.IdempotentOperation;
import com.ledgerline.ledger.application.OperationResult;
import com.ledgerline.ledger.application.StoredResponse;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AuthorizeHoldCommand;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.HoldId;
import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.security.ApiKeyPrincipal;
import com.ledgerline.shared.money.Money;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.enums.ParameterIn;
import io.swagger.v3.oas.annotations.headers.Header;
import io.swagger.v3.oas.annotations.media.Content;
import io.swagger.v3.oas.annotations.media.Schema;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.tags.Tag;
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

@RestController
@Tag(name = "Holds")
class HoldController {

  private static final String KEY_DESCRIPTION =
      "Client-chosen key, 1 to 255 visible ASCII characters, unique per API key";

  private final HoldService holds;
  private final IdempotentEndpoint endpoint;
  private final ResourceLookup resources;
  private final MoneyFormat money;
  private final ApiViews views;

  HoldController(
      HoldService holds,
      IdempotentEndpoint endpoint,
      ResourceLookup resources,
      MoneyFormat money,
      ApiViews views) {
    this.holds = holds;
    this.endpoint = endpoint;
    this.resources = resources;
    this.money = money;
    this.views = views;
  }

  @Operation(
      summary = "Authorize a hold",
      description =
          "Requires scope ledger:post and an Idempotency-Key. Records a PENDING authorization"
              + " transaction (pending debit of the source, pending credit of the destination),"
              + " which reduces the source's available balance at once. A no-negative source must"
              + " cover the hold. Replays return the original response with Idempotent-Replayed:"
              + " true.")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = KEY_DESCRIPTION,
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @ApiResponse(
      responseCode = "201",
      description = "Hold authorized, or replayed from an earlier identical request",
      headers = {
        @Header(
            name = IdempotentEndpoint.REPLAYED,
            description = "true when the response is a replay"),
        @Header(name = "Location", description = "URL of the hold")
      },
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = HoldResponse.class)))
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/holds",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<byte[]> authorize(
      @PathVariable UUID ledgerId,
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    LedgerId ledger = LedgerId.of(ledgerId);
    LedgerAccess.require(principal, ledger, "ledger");
    AuthorizeHoldRequest request = endpoint.parse(body, AuthorizeHoldRequest.class);
    AuthorizeHoldCommand command =
        new AuthorizeHoldCommand(
            ledger,
            AccountId.of(request.sourceAccountId()),
            AccountId.of(request.destinationAccountId()),
            money.parse(request.amount()),
            request.expiresAt(),
            request.description(),
            request.externalReference());
    PrincipalId caller = PrincipalId.of(principal.keyId());
    return endpoint.submit(
        principal,
        key,
        ledger,
        IdempotentOperation.AUTHORIZE_HOLD,
        "/v1/ledgers/" + ledgerId + "/holds",
        body,
        () -> {
          Hold hold = holds.authorize(caller, command);
          return result(hold, hold.authorizationTransactionId(), 201);
        });
  }

  @Operation(
      summary = "Capture a hold",
      description =
          "Requires scope ledger:post and an Idempotency-Key. Captures up to the authorized"
              + " amount, once: posts a separate HOLD_CAPTURE transaction, effective now, for the"
              + " captured amount and archives the authorization; any remainder is released. A"
              + " hold that is not AUTHORIZED is rejected with 409 HOLD_NOT_AUTHORIZED, one past"
              + " its expiry time with 409 HOLD_EXPIRED, the hold of a wallet payment with 409"
              + " HOLD_MANAGED_BY_PAYMENT (capture the payment instead).")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = KEY_DESCRIPTION,
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @ApiResponse(
      responseCode = "200",
      description = "Hold captured, or replayed from an earlier identical request",
      headers = {
        @Header(
            name = IdempotentEndpoint.REPLAYED,
            description = "true when the response is a replay"),
        @Header(name = "Location", description = "URL of the hold")
      },
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = HoldResponse.class)))
  @PostMapping(
      path = "/v1/holds/{holdId}/capture",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<byte[]> capture(
      @PathVariable UUID holdId,
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    Hold existing = resources.hold(principal, holdId);
    CaptureHoldRequest request = endpoint.parse(body, CaptureHoldRequest.class);
    Money amount = money.parse(request.amount());
    PrincipalId caller = PrincipalId.of(principal.keyId());
    return endpoint.submit(
        principal,
        key,
        existing.ledgerId(),
        IdempotentOperation.CAPTURE_HOLD,
        "/v1/holds/" + holdId + "/capture",
        body,
        () -> {
          Hold hold = holds.capture(caller, HoldId.of(holdId), amount);
          return result(hold, hold.captureTransactionId().orElseThrow(), 200);
        });
  }

  @Operation(
      summary = "Release a hold",
      description =
          "Requires scope ledger:post and an Idempotency-Key. Archives the authorization without"
              + " posting anything; the source's available balance is restored. The body may be"
              + " omitted. A hold that is not AUTHORIZED is rejected with 409 HOLD_NOT_AUTHORIZED,"
              + " the hold of a wallet payment with 409 HOLD_MANAGED_BY_PAYMENT (cancel the"
              + " payment instead).")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = KEY_DESCRIPTION,
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @ApiResponse(
      responseCode = "200",
      description = "Hold released, or replayed from an earlier identical request",
      headers = {
        @Header(
            name = IdempotentEndpoint.REPLAYED,
            description = "true when the response is a replay"),
        @Header(name = "Location", description = "URL of the hold")
      },
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = HoldResponse.class)))
  @PostMapping(path = "/v1/holds/{holdId}/release", produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<byte[]> release(
      @PathVariable UUID holdId,
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody(required = false) JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    Hold existing = resources.hold(principal, holdId);
    JsonNode requestBody = endpoint.bodyOrEmpty(body);
    endpoint.parse(requestBody, ReleaseHoldRequest.class);
    PrincipalId caller = PrincipalId.of(principal.keyId());
    return endpoint.submit(
        principal,
        key,
        existing.ledgerId(),
        IdempotentOperation.RELEASE_HOLD,
        "/v1/holds/" + holdId + "/release",
        requestBody,
        () -> result(holds.release(caller, HoldId.of(holdId)), null, 200));
  }

  @Operation(summary = "Get a hold", description = "Requires scope ledger:read.")
  @GetMapping(path = "/v1/holds/{holdId}", produces = MediaType.APPLICATION_JSON_VALUE)
  HoldResponse get(@PathVariable UUID holdId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    return views.hold(resources.hold(principal, holdId));
  }

  private OperationResult result(
      Hold hold, com.ledgerline.ledger.domain.TransactionId transactionId, int status) {
    return new OperationResult(
        OperationResult.ResourceType.HOLD,
        hold.id().value(),
        transactionId,
        new StoredResponse(status, endpoint.write(views.hold(hold)), "/v1/holds/" + hold.id()));
  }
}
