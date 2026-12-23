package com.ledgerline.api;

import com.ledgerline.ledger.application.BalanceRebuildService;
import com.ledgerline.ledger.domain.BalanceRebuild;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.security.ApiKeyPrincipal;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.media.Content;
import io.swagger.v3.oas.annotations.media.Schema;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.tags.Tag;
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
@Tag(name = "Verification")
class BalanceRebuildController {

  private final BalanceRebuildService rebuilds;
  private final ResourceLookup resources;

  BalanceRebuildController(BalanceRebuildService rebuilds, ResourceLookup resources) {
    this.rebuilds = rebuilds;
    this.resources = resources;
  }

  @Operation(
      summary = "Rebuild a ledger's balances from its journal",
      description =
          "VERIFY (the default) recomputes every account's balance and version from its entries"
              + " in one snapshot and reports the differences without changing anything. REPAIR"
              + " rewrites the balance rows that differ; it is rejected with 409 NO_BALANCE_DRIFT"
              + " when none does. Every run is recorded. Requires scope ledger:admin.")
  @ApiResponse(
      responseCode = "201",
      description = "Run completed and recorded",
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = BalanceRebuildResponse.class)))
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/balance-rebuilds",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<BalanceRebuildResponse> rebuild(
      @PathVariable UUID ledgerId,
      @RequestBody(required = false) BalanceRebuildRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId id = resources.ledger(principal, ledgerId);
    PrincipalId requestedBy = PrincipalId.of(principal.keyId());
    BalanceRebuild rebuild =
        request != null && request.mode() == BalanceRebuild.Mode.REPAIR
            ? rebuilds.repair(id, requestedBy)
            : rebuilds.verify(id, requestedBy);
    return ResponseEntity.created(URI.create("/v1/balance-rebuilds/" + rebuild.id()))
        .body(BalanceRebuildResponse.of(rebuild));
  }

  @Operation(summary = "Get a balance rebuild", description = "Requires scope ledger:admin.")
  @GetMapping(
      path = "/v1/balance-rebuilds/{rebuildId}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  BalanceRebuildResponse get(
      @PathVariable UUID rebuildId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    BalanceRebuild rebuild =
        rebuilds.find(rebuildId).orElseThrow(() -> ApiException.notFound("balance rebuild"));
    LedgerAccess.require(principal, rebuild.ledgerId(), "balance rebuild");
    return BalanceRebuildResponse.of(rebuild);
  }
}
