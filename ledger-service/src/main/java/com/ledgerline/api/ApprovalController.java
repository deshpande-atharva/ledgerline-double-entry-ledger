package com.ledgerline.api;

import com.ledgerline.api.ApprovalRequests.AdjustmentRequest;
import com.ledgerline.api.ApprovalRequests.AdjustmentView;
import com.ledgerline.api.ApprovalRequests.ApprovalPage;
import com.ledgerline.api.ApprovalRequests.ApprovalResponse;
import com.ledgerline.api.ApprovalRequests.CandidateList;
import com.ledgerline.api.ApprovalRequests.CandidateResponse;
import com.ledgerline.api.ApprovalRequests.CreateApprovalRequest;
import com.ledgerline.api.ApprovalRequests.DecisionRequest;
import com.ledgerline.api.ApprovalRequests.EntryView;
import com.ledgerline.api.ApprovalRequests.ManualMatchProposalRequest;
import com.ledgerline.api.ApprovalRequests.ManualMatchView;
import com.ledgerline.approvals.application.ApprovalService;
import com.ledgerline.approvals.application.ApprovalService.Proposal;
import com.ledgerline.approvals.domain.AdjustmentProposal;
import com.ledgerline.approvals.domain.ApprovalAction;
import com.ledgerline.approvals.domain.ApprovalErrorCode;
import com.ledgerline.approvals.domain.ApprovalRequest;
import com.ledgerline.approvals.domain.ApprovalStatus;
import com.ledgerline.ledger.application.StoredResponse;
import com.ledgerline.ledger.application.SubmissionOutcome;
import com.ledgerline.ledger.domain.IdempotencyKey;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.reconciliation.application.ReconciliationQueryService;
import com.ledgerline.reconciliation.domain.MatchCandidate;
import com.ledgerline.reconciliation.domain.ReconciliationBreak;
import com.ledgerline.security.ApiKeyPrincipal;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.enums.ParameterIn;
import io.swagger.v3.oas.annotations.headers.Header;
import io.swagger.v3.oas.annotations.media.Content;
import io.swagger.v3.oas.annotations.media.Schema;
import io.swagger.v3.oas.annotations.parameters.RequestBody;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.tags.Tag;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.Base64;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestHeader;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

@RestController
@Tag(name = "Approvals", description = "Maker-checker approval of protected actions")
class ApprovalController {

  private static final int MAX_LIMIT = 200;
  private static final String CURSOR_PREFIX = "a1.";

  private final ApprovalService approvals;
  private final ReconciliationQueryService reconciliation;
  private final IdempotentEndpoint endpoint;
  private final MoneyFormat money;
  private final JsonMapper json;

  ApprovalController(
      ApprovalService approvals,
      ReconciliationQueryService reconciliation,
      IdempotentEndpoint endpoint,
      MoneyFormat money,
      JsonMapper json) {
    this.approvals = approvals;
    this.reconciliation = reconciliation;
    this.endpoint = endpoint;
    this.money = money;
    this.json = json;
  }

  @Operation(
      operationId = "proposeApprovalRequest",
      summary = "Propose an action for approval",
      description =
          "Requires scope ledger:admin and an Idempotency-Key. ADJUSTMENT proposes an adjustment"
              + " transaction, which is the only way to adjust bank cash, settlement clearing,"
              + " payouts in transit or a merchant payable, or to post any adjustment above the"
              + " ledger's adjustment threshold. WRITE_OFF proposes the adjustment of bank cash"
              + " that writes off a bank statement break. MANUAL_MATCH proposes matching the line"
              + " of an AMBIGUOUS_MATCH break to one of its candidates: one settlement batch or"
              + " payout, or several of one kind whose amounts sum to the line. The"
              + " request takes effect only when a different key with ledger:approve approves it"
              + " before it expires. A break has at most one live request (409"
              + " APPROVAL_REQUEST_EXISTS).")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = "Client-chosen key, 1 to 255 visible ASCII characters, unique per API key",
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @RequestBody(content = @Content(schema = @Schema(implementation = CreateApprovalRequest.class)))
  @ApiResponse(
      responseCode = "201",
      description = "Proposed, or replayed from an earlier identical request",
      headers = {
        @Header(
            name = IdempotentEndpoint.REPLAYED,
            description = "true when the response is a replay"),
        @Header(name = "Location", description = "URL of the approval request")
      },
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = ApprovalResponse.class)))
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/approval-requests",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<byte[]> propose(
      @PathVariable UUID ledgerId,
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @org.springframework.web.bind.annotation.RequestBody JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    CreateApprovalRequest request = endpoint.parse(body, CreateApprovalRequest.class);
    Proposal proposal =
        new Proposal(
            request.action(),
            request.reason(),
            Optional.ofNullable(request.adjustment()).map(this::adjustment),
            Optional.ofNullable(request.breakId()),
            Optional.ofNullable(request.candidateId()));
    return IdempotentEndpoint.respond(
        approvals.propose(
            PrincipalId.of(principal.keyId()),
            key,
            endpoint.fingerprint("/v1/ledgers/" + ledgerId + "/approval-requests", body),
            ledgerId,
            proposal,
            r -> new StoredResponse(201, endpoint.write(view(r)))));
  }

  @Operation(
      operationId = "proposeManualMatch",
      summary = "Propose a manual match from a candidate",
      description =
          "Requires scope ledger:admin and an Idempotency-Key. Shorthand for a MANUAL_MATCH"
              + " approval request on the break: the line of an AMBIGUOUS_MATCH bank statement"
              + " break is matched to the stored candidate, posting bank cash as an automatic"
              + " match would, once a different key approves it. A many-to-one candidate posts"
              + " bank cash once for the line and records each of its subjects; a subject matched"
              + " meanwhile makes the approval fail (422 MANUAL_MATCH_NOT_POSSIBLE).")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = "Client-chosen key, 1 to 255 visible ASCII characters, unique per API key",
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @RequestBody(
      content = @Content(schema = @Schema(implementation = ManualMatchProposalRequest.class)))
  @ApiResponse(
      responseCode = "201",
      description = "Proposed, or replayed from an earlier identical request",
      headers = {
        @Header(
            name = IdempotentEndpoint.REPLAYED,
            description = "true when the response is a replay"),
        @Header(name = "Location", description = "URL of the approval request")
      },
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = ApprovalResponse.class)))
  @PostMapping(
      path = "/v1/reconciliation-breaks/{breakId}/manual-match-requests",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<byte[]> proposeManualMatch(
      @PathVariable UUID breakId,
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @org.springframework.web.bind.annotation.RequestBody JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    ReconciliationBreak b = accessibleBreak(breakId, principal);
    ManualMatchProposalRequest request = endpoint.parse(body, ManualMatchProposalRequest.class);
    return IdempotentEndpoint.respond(
        approvals.propose(
            PrincipalId.of(principal.keyId()),
            key,
            endpoint.fingerprint(
                "/v1/reconciliation-breaks/" + breakId + "/manual-match-requests", body),
            b.ledgerId(),
            new Proposal(
                ApprovalAction.MANUAL_MATCH,
                request.reason(),
                Optional.empty(),
                Optional.of(breakId),
                Optional.of(request.candidateId())),
            r -> new StoredResponse(201, endpoint.write(view(r)))));
  }

  @Operation(
      operationId = "approveApprovalRequest",
      summary = "Approve and execute a request",
      description =
          "Requires scope ledger:approve and an Idempotency-Key. The key that proposed the request"
              + " cannot approve it (403 SELF_APPROVAL_FORBIDDEN). Approving executes the action"
              + " in the same transaction; if the action fails (for example a closed period or an"
              + " overdraft) nothing is recorded and the request stays PROPOSED. A decided request"
              + " is 409 APPROVAL_REQUEST_DECIDED, an expired one 409 APPROVAL_REQUEST_EXPIRED.")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = "Client-chosen key, 1 to 255 visible ASCII characters, unique per API key",
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @RequestBody(
      required = false,
      content = @Content(schema = @Schema(implementation = DecisionRequest.class)))
  @ApiResponse(
      responseCode = "200",
      description = "Executed, or replayed from an earlier identical request",
      headers = {
        @Header(
            name = IdempotentEndpoint.REPLAYED,
            description = "true when the response is a replay"),
        @Header(name = "Location", description = "URL of the approval request")
      },
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = ApprovalResponse.class)))
  @PostMapping(
      path = "/v1/approval-requests/{requestId}/approve",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<byte[]> approve(
      @PathVariable UUID requestId,
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @org.springframework.web.bind.annotation.RequestBody(required = false) JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    return decide(requestId, idempotencyKey, body, principal, true);
  }

  @Operation(
      operationId = "rejectApprovalRequest",
      summary = "Reject a request",
      description =
          "Requires scope ledger:approve and an Idempotency-Key. The key that proposed the request"
              + " cannot reject it. Nothing is executed.")
  @Parameter(
      name = IdempotentEndpoint.IDEMPOTENCY_KEY,
      in = ParameterIn.HEADER,
      required = true,
      description = "Client-chosen key, 1 to 255 visible ASCII characters, unique per API key",
      schema =
          @Schema(type = "string", minLength = 1, maxLength = 255, pattern = "^[\\x21-\\x7E]+$"))
  @RequestBody(
      required = false,
      content = @Content(schema = @Schema(implementation = DecisionRequest.class)))
  @ApiResponse(
      responseCode = "200",
      description = "Rejected, or replayed from an earlier identical request",
      headers = {
        @Header(
            name = IdempotentEndpoint.REPLAYED,
            description = "true when the response is a replay"),
        @Header(name = "Location", description = "URL of the approval request")
      },
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = ApprovalResponse.class)))
  @PostMapping(
      path = "/v1/approval-requests/{requestId}/reject",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<byte[]> reject(
      @PathVariable UUID requestId,
      @Parameter(hidden = true)
          @RequestHeader(name = IdempotentEndpoint.IDEMPOTENCY_KEY, required = false)
          String idempotencyKey,
      @org.springframework.web.bind.annotation.RequestBody(required = false) JsonNode body,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    return decide(requestId, idempotencyKey, body, principal, false);
  }

  @Operation(
      operationId = "getApprovalRequest",
      summary = "Get an approval request",
      description = "Requires scope ledger:admin or ledger:approve.")
  @GetMapping(
      path = "/v1/approval-requests/{requestId}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ApprovalResponse get(
      @PathVariable UUID requestId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    return view(accessibleRequest(requestId, principal));
  }

  @Operation(
      operationId = "listApprovalRequests",
      summary = "List a ledger's approval requests",
      description =
          "Requires scope ledger:admin or ledger:approve. Oldest first, optionally by status, with"
              + " keyset pagination.")
  @GetMapping(
      path = "/v1/ledgers/{ledgerId}/approval-requests",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ApprovalPage list(
      @PathVariable UUID ledgerId,
      @RequestParam(required = false) ApprovalStatus status,
      @RequestParam(required = false) String cursor,
      @RequestParam(defaultValue = "50") int limit,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    if (limit < 1 || limit > MAX_LIMIT) {
      throw ApiException.badRequest("INVALID_LIMIT", "limit must be between 1 and " + MAX_LIMIT);
    }
    Optional<String[]> after = Optional.ofNullable(cursor).map(ApprovalController::decode);
    List<ApprovalRequest> page =
        approvals.list(
            ledgerId,
            Optional.ofNullable(status),
            after.map(a -> Instant.parse(a[0])),
            after.map(a -> UUID.fromString(a[1])),
            limit + 1);
    List<ApprovalRequest> items = page.size() > limit ? page.subList(0, limit) : page;
    String next =
        page.size() > limit
            ? encode(items.getLast().createdAt() + "|" + items.getLast().id())
            : null;
    return new ApprovalPage(items.stream().map(this::view).toList(), next);
  }

  @Operation(
      operationId = "listReconciliationBreakCandidates",
      summary = "List the stored candidates of a reconciliation break",
      description =
          "Requires scope ledger:read. The candidates an AMBIGUOUS_MATCH break was opened with,"
              + " best first, each with its matching pass, subjects, amount and the structured"
              + " score that ranked it. Other breaks have none.")
  @GetMapping(
      path = "/v1/reconciliation-breaks/{breakId}/candidates",
      produces = MediaType.APPLICATION_JSON_VALUE)
  CandidateList candidates(
      @PathVariable UUID breakId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    ReconciliationBreak b = accessibleBreak(breakId, principal);
    CurrencyCode currency = CurrencyCode.of(b.currency());
    List<CandidateResponse> items =
        reconciliation.candidates(breakId).stream().map(c -> candidate(c, currency)).toList();
    return new CandidateList(b.id(), b.kind().name(), items);
  }

  static HttpStatus statusOf(ApprovalErrorCode code) {
    return switch (code) {
      case APPROVAL_REQUEST_NOT_FOUND -> HttpStatus.NOT_FOUND;
      case SELF_APPROVAL_FORBIDDEN -> HttpStatus.FORBIDDEN;
      case APPROVAL_REQUEST_EXISTS, APPROVAL_REQUEST_DECIDED, APPROVAL_REQUEST_EXPIRED ->
          HttpStatus.CONFLICT;
      case INVALID_APPROVAL_REQUEST -> HttpStatus.UNPROCESSABLE_CONTENT;
    };
  }

  private ResponseEntity<byte[]> decide(
      UUID requestId,
      String idempotencyKey,
      JsonNode body,
      ApiKeyPrincipal principal,
      boolean approve) {
    IdempotencyKey key = endpoint.key(idempotencyKey);
    accessibleRequest(requestId, principal);
    JsonNode decisionBody = endpoint.bodyOrEmpty(body);
    DecisionRequest decision = endpoint.parse(decisionBody, DecisionRequest.class);
    String path = "/v1/approval-requests/" + requestId + (approve ? "/approve" : "/reject");
    PrincipalId actor = PrincipalId.of(principal.keyId());
    byte[] fingerprint = endpoint.fingerprint(path, decisionBody);
    SubmissionOutcome outcome =
        approve
            ? approvals.approve(
                actor,
                key,
                fingerprint,
                requestId,
                decision.note(),
                r -> new StoredResponse(200, endpoint.write(view(r))))
            : approvals.reject(
                actor,
                key,
                fingerprint,
                requestId,
                decision.note(),
                r -> new StoredResponse(200, endpoint.write(view(r))));
    return IdempotentEndpoint.respond(outcome);
  }

  private ApprovalRequest accessibleRequest(UUID requestId, ApiKeyPrincipal principal) {
    ApprovalRequest r = approvals.find(requestId);
    LedgerAccess.require(principal, LedgerId.of(r.ledgerId()), "approval request");
    return r;
  }

  private ReconciliationBreak accessibleBreak(UUID breakId, ApiKeyPrincipal principal) {
    ReconciliationBreak b = reconciliation.breakById(breakId);
    LedgerAccess.require(principal, LedgerId.of(b.ledgerId()), "reconciliation break");
    return b;
  }

  private AdjustmentProposal adjustment(AdjustmentRequest a) {
    return new AdjustmentProposal(
        a.description(),
        Optional.ofNullable(a.effectiveAt()),
        Optional.ofNullable(a.externalReference()),
        Optional.ofNullable(a.adjustsTransactionId()),
        a.entries().stream()
            .map(e -> {
              Money amount = money.parse(e.amount());
              return new AdjustmentProposal.Line(
                  e.accountId(),
                  e.direction().name(),
                  amount.amountMinor(),
                  amount.currency().value());
            })
            .toList());
  }

  private ApprovalResponse view(ApprovalRequest r) {
    AdjustmentView adjustment =
        approvals
            .adjustmentOf(r)
            .map(a ->
                new AdjustmentView(
                    a.description(),
                    a.effectiveAt().map(Instant::toString).orElse(null),
                    a.externalReference().orElse(null),
                    a.adjustsTransactionId().orElse(null),
                    a.entries().stream()
                        .map(e ->
                            new EntryView(
                                e.accountId(),
                                e.direction(),
                                money.format(e.amountMinor(), CurrencyCode.of(e.currency()))))
                        .toList()))
            .orElse(null);
    ManualMatchView manualMatch =
        approvals
            .manualMatchOf(r)
            .map(m ->
                new ManualMatchView(
                    m.candidateId(),
                    m.rank(),
                    m.pass(),
                    m.subjectType(),
                    m.subjectIds(),
                    money.format(m.amountMinor(), CurrencyCode.of(m.currency()))))
            .orElse(null);
    return new ApprovalResponse(
        r.id(),
        r.ledgerId(),
        r.action().name(),
        r.status().name(),
        r.reason(),
        r.breakId().orElse(null),
        r.candidateId().orElse(null),
        r.ruleSetVersion().orElse(null),
        adjustment,
        manualMatch,
        r.requestedBy(),
        r.expiresAt().toString(),
        r.decidedBy().orElse(null),
        r.decidedAt().map(Instant::toString).orElse(null),
        r.decisionNote().orElse(null),
        r.executedTransactionId().orElse(null),
        r.executedMatchId().orElse(null),
        r.executedAt().map(Instant::toString).orElse(null),
        r.createdAt().toString());
  }

  private CandidateResponse candidate(MatchCandidate c, CurrencyCode currency) {
    return new CandidateResponse(
        c.id(),
        c.rank(),
        c.pass().name(),
        c.subjectType().name(),
        c.subjectIds(),
        money.format(c.amountMinor(), currency),
        json.readTree(c.scoreJson()),
        c.ruleSetVersion());
  }

  private static String encode(String raw) {
    return CURSOR_PREFIX
        + Base64.getUrlEncoder()
            .withoutPadding()
            .encodeToString(raw.getBytes(StandardCharsets.UTF_8));
  }

  private static String[] decode(String cursor) {
    try {
      if (!cursor.startsWith(CURSOR_PREFIX)) {
        throw new IllegalArgumentException();
      }
      String[] parts =
          new String(
                  Base64.getUrlDecoder().decode(cursor.substring(CURSOR_PREFIX.length())),
                  StandardCharsets.UTF_8)
              .split("\\|");
      if (parts.length != 2) {
        throw new IllegalArgumentException();
      }
      Instant.parse(parts[0]);
      UUID.fromString(parts[1]);
      return parts;
    } catch (RuntimeException e) {
      throw ApiException.badRequest("INVALID_CURSOR", "the cursor is not valid for this listing");
    }
  }
}
