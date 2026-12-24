package com.ledgerline.api;

import com.ledgerline.verification.VerificationRun;
import io.swagger.v3.oas.annotations.media.Schema;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.UUID;

record VerificationRunResponse(
    UUID id,
    UUID ledgerId,
    VerificationRun.Trigger trigger,
    @Schema(nullable = true) UUID requestedBy,
    Instant startedAt,
    Instant finishedAt,
    VerificationRun.Status status,
    String snapshotIsolation,
    long transactionsChecked,
    long entriesChecked,
    long accountsChecked,
    List<ViolationResponse> violations,
    @Schema(
            description =
                "Conditions needing attention that break no invariant, such as payments in flight"
                    + " longer than the recovery threshold")
        List<WarningResponse> warnings) {

  record ViolationResponse(String invariant, String check, Map<String, String> detail) {}

  record WarningResponse(String check, String severity, Map<String, String> detail) {}

  static VerificationRunResponse of(VerificationRun run) {
    return new VerificationRunResponse(
        run.id(),
        run.ledgerId(),
        run.trigger(),
        run.requestedBy().orElse(null),
        run.startedAt(),
        run.finishedAt(),
        run.status(),
        run.snapshotIsolation(),
        run.transactionsChecked(),
        run.entriesChecked(),
        run.accountsChecked(),
        run.violations().stream()
            .map(v -> new ViolationResponse(v.invariant(), v.check(), v.detail()))
            .toList(),
        run.warnings().stream()
            .map(w -> new WarningResponse(w.check(), w.severity().name(), w.detail()))
            .toList());
  }
}
