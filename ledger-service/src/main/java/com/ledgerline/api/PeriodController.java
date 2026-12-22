package com.ledgerline.api;

import com.ledgerline.ledger.application.PeriodService;
import com.ledgerline.ledger.domain.AccountingPeriod;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.security.ApiKeyPrincipal;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.media.Content;
import io.swagger.v3.oas.annotations.media.Schema;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import java.net.URI;
import java.util.UUID;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "Accounting periods")
class PeriodController {

  private final PeriodService periods;
  private final ResourceLookup resources;
  private final ApiViews views;

  PeriodController(PeriodService periods, ResourceLookup resources, ApiViews views) {
    this.periods = periods;
    this.resources = resources;
    this.views = views;
  }

  @Operation(
      summary = "Open an accounting period",
      description =
          "Requires scope ledger:admin. Periods are half-open [startsAt, endsAt) in UTC and may"
              + " not overlap (409 PERIOD_OVERLAP) or end before a closed period (409"
              + " PERIOD_BEFORE_CLOSED_PERIOD). A new ledger already has periods for the current"
              + " and the next UTC calendar month.")
  @ApiResponse(
      responseCode = "201",
      description = "Period opened",
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = PeriodResponse.class)))
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/periods",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<PeriodResponse> open(
      @PathVariable UUID ledgerId,
      @Valid @RequestBody OpenPeriodRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId ledger = resources.ledger(principal, ledgerId);
    AccountingPeriod period = periods.open(ledger, request.startsAt(), request.endsAt());
    return ResponseEntity.created(URI.create("/v1/periods/" + period.id()))
        .body(views.period(period, null));
  }

  @Operation(
      summary = "List a ledger's accounting periods",
      description = "Ordered by start. Requires scope ledger:read.")
  @GetMapping(path = "/v1/ledgers/{ledgerId}/periods", produces = MediaType.APPLICATION_JSON_VALUE)
  PeriodListResponse list(
      @PathVariable UUID ledgerId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId ledger = resources.ledger(principal, ledgerId);
    return new PeriodListResponse(
        periods.periods(ledger).stream().map(p -> views.period(p, null)).toList());
  }

  @Operation(
      summary = "Get an accounting period",
      description = "Includes the closing balances of a closed period. Requires scope ledger:read.")
  @GetMapping(path = "/v1/periods/{periodId}", produces = MediaType.APPLICATION_JSON_VALUE)
  PeriodResponse get(
      @PathVariable UUID periodId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    AccountingPeriod period = resources.period(principal, periodId);
    return views.period(period, period.open() ? null : periods.closingBalances(period.id()));
  }

  @Operation(
      summary = "Close an accounting period",
      description =
          "Requires scope ledger:admin. Waits for postings in flight into the period, then"
              + " closes it and records every account's cumulative posted sums up to its end."
              + " Postings into a closed period are rejected with PERIOD_CLOSED. A period closes"
              + " once (409 PERIOD_ALREADY_CLOSED), only after its end (409 PERIOD_NOT_ENDED) and"
              + " only when every earlier period is closed (409 PERIOD_CLOSE_OUT_OF_ORDER).")
  @PostMapping(path = "/v1/periods/{periodId}/close", produces = MediaType.APPLICATION_JSON_VALUE)
  PeriodResponse close(
      @PathVariable UUID periodId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    AccountingPeriod existing = resources.period(principal, periodId);
    AccountingPeriod closed = periods.close(PrincipalId.of(principal.keyId()), existing.id());
    return views.period(closed, periods.closingBalances(closed.id()));
  }
}
