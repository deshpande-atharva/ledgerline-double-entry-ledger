package com.ledgerline.api;

import com.ledgerline.approvals.domain.ApprovalAction;
import io.swagger.v3.oas.annotations.media.Schema;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotBlank;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.time.Instant;
import java.util.List;
import java.util.UUID;
import tools.jackson.databind.JsonNode;

/** Request and response bodies of the approvals API. */
final class ApprovalRequests {

  private ApprovalRequests() {}

  @Schema(description = "A proposed action that takes effect only when another key approves it")
  record CreateApprovalRequest(
      @Schema(description = "ADJUSTMENT, WRITE_OFF or MANUAL_MATCH") @NotNull ApprovalAction action,
      @Schema(description = "Why the action is needed") @NotBlank @Size(max = 500) String reason,
      @Schema(description = "The adjustment to post; required for ADJUSTMENT and WRITE_OFF") @Valid
          AdjustmentRequest adjustment,
      @Schema(
              description =
                  "The bank statement break to write off or match; WRITE_OFF and" + " MANUAL_MATCH")
          UUID breakId,
      @Schema(description = "The stored candidate to match; MANUAL_MATCH only") UUID candidateId) {}

  @Schema(description = "An ADJUSTMENT transaction to post when the request is approved")
  record AdjustmentRequest(
      @Size(max = 500) String description,
      @Schema(description = "Effective time; defaults to the time of approval") Instant effectiveAt,
      @Size(min = 1, max = 128) String externalReference,
      @Schema(description = "Transaction of the same ledger that this adjustment corrects")
          UUID adjustsTransactionId,
      @NotNull @Size(min = 2, max = 100) @Valid List<@NotNull EntryRequest> entries) {}

  @Schema(description = "A manual match of an ambiguous break's line to one of its candidates")
  record ManualMatchProposalRequest(
      @NotNull UUID candidateId, @NotBlank @Size(max = 500) String reason) {}

  @Schema(description = "An approver's decision")
  record DecisionRequest(@Size(max = 500) String note) {}

  record AdjustmentView(
      String description,
      String effectiveAt,
      String externalReference,
      UUID adjustsTransactionId,
      List<EntryView> entries) {}

  record EntryView(UUID accountId, String direction, MoneyJson amount) {}

  record ManualMatchView(
      UUID candidateId,
      int candidateRank,
      String pass,
      String subjectType,
      List<UUID> subjectIds,
      MoneyJson amount) {}

  @Schema(description = "An approval request")
  record ApprovalResponse(
      UUID id,
      UUID ledgerId,
      String action,
      String status,
      String reason,
      UUID breakId,
      UUID candidateId,
      String ruleSetVersion,
      AdjustmentView adjustment,
      ManualMatchView manualMatch,
      UUID requestedBy,
      String expiresAt,
      UUID decidedBy,
      String decidedAt,
      String decisionNote,
      UUID executedTransactionId,
      UUID executedMatchId,
      String executedAt,
      String createdAt) {}

  record ApprovalPage(List<ApprovalResponse> items, String nextCursor) {}

  record CandidateResponse(
      UUID id,
      int rank,
      String pass,
      String subjectType,
      List<UUID> subjectIds,
      MoneyJson amount,
      JsonNode score,
      String ruleSetVersion) {}

  record CandidateList(UUID breakId, String breakKind, List<CandidateResponse> items) {}
}
