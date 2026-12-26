package com.ledgerline.api;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payouts.application.PayoutIntegrityIncidents;
import com.ledgerline.payouts.domain.PayoutIntegrityIncident;
import com.ledgerline.security.ApiKeyPrincipal;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import java.util.List;
import java.util.UUID;
import org.springframework.http.MediaType;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "Payouts")
class PayoutIncidentController {

  private static final int MAX_INCIDENTS = 500;

  private final PayoutIntegrityIncidents incidents;

  PayoutIncidentController(PayoutIntegrityIncidents incidents) {
    this.incidents = incidents;
  }

  @Operation(
      operationId = "listPayoutIncidents",
      summary = "List a ledger's payout integrity incidents",
      description =
          "Requires scope ledger:admin. Payout writes the database rejected at commit as"
              + " inconsistent after they passed the application's checks (500"
              + " PAYOUT_INTEGRITY_VIOLATION). Open incidents come first, newest first; at most"
              + " 500 are returned.")
  @GetMapping(
      path = "/v1/ledgers/{ledgerId}/payout-incidents",
      produces = MediaType.APPLICATION_JSON_VALUE)
  List<PayoutIncidentResponse> list(
      @PathVariable UUID ledgerId,
      @Parameter(description = "Only incidents not yet resolved")
          @RequestParam(defaultValue = "false")
          boolean open,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    return incidents.ofLedger(LedgerId.of(ledgerId), open, MAX_INCIDENTS).stream()
        .map(PayoutIncidentController::view)
        .toList();
  }

  @Operation(
      operationId = "resolvePayoutIncident",
      summary = "Resolve a payout integrity incident",
      description =
          "Requires scope ledger:admin. Records who resolved the incident and how; it then stops"
              + " counting as a CRITICAL review item. Resolving a resolved incident returns it"
              + " unchanged.")
  @PostMapping(
      path = "/v1/payout-incidents/{incidentId}/resolve",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  PayoutIncidentResponse resolve(
      @PathVariable UUID incidentId,
      @Valid @RequestBody ResolvePayoutIncidentRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    PayoutIntegrityIncident incident = incidents.incident(incidentId);
    LedgerAccess.require(principal, LedgerId.of(incident.ledgerId()), "payout incident");
    return view(incidents.resolve(incidentId, PrincipalId.of(principal.keyId()), request.note()));
  }

  private static PayoutIncidentResponse view(PayoutIntegrityIncident i) {
    return new PayoutIncidentResponse(
        i.id(),
        i.ledgerId(),
        i.payoutId().orElse(null),
        i.operation(),
        i.sqlState(),
        i.detail(),
        i.occurredAt().toString(),
        i.resolvedAt().map(Object::toString).orElse(null),
        i.resolutionNote().orElse(null));
  }
}
