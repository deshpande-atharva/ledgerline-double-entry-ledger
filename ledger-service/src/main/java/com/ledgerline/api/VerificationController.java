package com.ledgerline.api;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.security.ApiKeyPrincipal;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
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
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "Verification")
class VerificationController {

  private final VerificationService verification;
  private final ResourceLookup resources;

  VerificationController(VerificationService verification, ResourceLookup resources) {
    this.verification = verification;
    this.resources = resources;
  }

  @Operation(
      summary = "Verify a ledger's invariants now",
      description =
          "Runs every check against one consistent database snapshot and records the run."
              + " Requires scope ledger:admin.")
  @ApiResponse(
      responseCode = "201",
      description = "Run completed and recorded",
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = VerificationRunResponse.class)))
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/verification-runs",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<VerificationRunResponse> run(
      @PathVariable UUID ledgerId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId id = resources.ledger(principal, ledgerId);
    VerificationRun run =
        verification.run(id, VerificationRun.Trigger.ON_DEMAND, principal.keyId());
    return ResponseEntity.created(URI.create("/v1/verification-runs/" + run.id()))
        .body(VerificationRunResponse.of(run));
  }

  @Operation(summary = "Get a verification run", description = "Requires scope ledger:admin.")
  @GetMapping(path = "/v1/verification-runs/{runId}", produces = MediaType.APPLICATION_JSON_VALUE)
  VerificationRunResponse get(
      @PathVariable UUID runId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    VerificationRun run =
        verification.find(runId).orElseThrow(() -> ApiException.notFound("verification run"));
    LedgerAccess.require(principal, LedgerId.of(run.ledgerId()), "verification run");
    return VerificationRunResponse.of(run);
  }
}
