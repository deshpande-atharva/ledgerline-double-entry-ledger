package com.ledgerline.api;

import com.ledgerline.ledger.application.FxConversionService;
import com.ledgerline.ledger.application.IdempotentOperation;
import com.ledgerline.ledger.application.OperationResult;
import com.ledgerline.ledger.application.StoredResponse;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.FxConversion;
import com.ledgerline.ledger.domain.FxConversionCommand;
import com.ledgerline.ledger.domain.FxRate;
import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerId;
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
@Tag(name = "FX conversions")
class FxConversionController {

  private final FxConversionService fx;
  private final IdempotentEndpoint endpoint;
  private final ResourceLookup resources;
  private final MoneyFormat money;
  private final ApiViews views;

  FxConversionController(
      FxConversionService fx,
      IdempotentEndpoint endpoint,
      ResourceLookup resources,
      MoneyFormat money,
      ApiViews views) {
    this.fx = fx;
    this.endpoint = endpoint;
    this.resources = resources;
    this.money = money;
    this.views = views;
  }

  @Operation(
      summary = "Convert between currencies",
      description =
          "Requires scope ledger:post and an Idempotency-Key. Posts one FX_CONVERSION transaction"
              + " with four legs that balance in each currency: the source account is debited the"
              + " source amount against the source currency's FX position account, and the target"
              + " currency's FX position account is debited the converted amount against the"
              + " target account. The converted amount is sourceAmount x rate, computed exactly in"
              + " minor units and rounded HALF_EVEN; the unrounded value and the residual are"
              + " recorded. Both currencies need an FX position account (422"
              + " FX_POSITION_ACCOUNT_MISSING); a no-negative source must cover the amount."
              + " Replays return the original response with Idempotent-Replayed: true.")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = "Client-chosen key, 1 to 255 visible ASCII characters, unique per API key",
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @ApiResponse(
      responseCode = "201",
      description = "Conversion posted, or replayed from an earlier identical request",
      headers = {
        @Header(
            name = IdempotentEndpoint.REPLAYED,
            description = "true when the response is a replay"),
        @Header(name = "Location", description = "URL of the conversion")
      },
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = FxConversionResponse.class)))
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/fx-conversions",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<byte[]> convert(
      @PathVariable UUID ledgerId,
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @RequestBody JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    LedgerId ledger = LedgerId.of(ledgerId);
    LedgerAccess.require(principal, ledger, "ledger");
    ConvertFxRequest request = endpoint.parse(body, ConvertFxRequest.class);
    FxConversionCommand command =
        new FxConversionCommand(
            ledger,
            AccountId.of(request.sourceAccountId()),
            AccountId.of(request.targetAccountId()),
            money.parse(request.sourceAmount()),
            FxRate.parse(request.rate()),
            request.rateSource(),
            request.quoteReference(),
            request.description(),
            request.externalReference(),
            request.effectiveAt());
    PrincipalId caller = PrincipalId.of(principal.keyId());
    return endpoint.submit(
        principal,
        key,
        ledger,
        IdempotentOperation.CONVERT_FX,
        "/v1/ledgers/" + ledgerId + "/fx-conversions",
        body,
        () -> {
          FxConversion conversion = fx.convert(caller, command);
          return new OperationResult(
              OperationResult.ResourceType.FX_CONVERSION,
              conversion.id().value(),
              conversion.transactionId(),
              new StoredResponse(
                  201,
                  endpoint.write(views.fxConversion(conversion)),
                  "/v1/fx-conversions/" + conversion.id()));
        });
  }

  @Operation(summary = "Get an FX conversion", description = "Requires scope ledger:read.")
  @GetMapping(
      path = "/v1/fx-conversions/{conversionId}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  FxConversionResponse get(
      @PathVariable UUID conversionId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    return views.fxConversion(resources.fxConversion(principal, conversionId));
  }

  @Operation(
      summary = "FX positions of a ledger",
      description =
          "Requires scope ledger:read. For each currency with an FX position account, the posted"
              + " balance of that account from the current materialized balances.")
  @GetMapping(
      path = "/v1/ledgers/{ledgerId}/fx-positions",
      produces = MediaType.APPLICATION_JSON_VALUE)
  FxPositionListResponse positions(
      @PathVariable UUID ledgerId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    return views.fxPositions(fx.positions(resources.ledger(principal, ledgerId)));
  }
}
