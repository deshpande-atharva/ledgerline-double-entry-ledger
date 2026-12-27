package com.ledgerline.api;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.reconciliation.application.BreakService;
import com.ledgerline.reconciliation.application.InboundFileService;
import com.ledgerline.reconciliation.application.InboundFileService.Submission;
import com.ledgerline.reconciliation.application.ReconciliationJobService.JobRun;
import com.ledgerline.reconciliation.application.ReconciliationQueryService;
import com.ledgerline.reconciliation.application.ReconciliationQueryService.DailySummary;
import com.ledgerline.reconciliation.domain.BreakFilter;
import com.ledgerline.reconciliation.domain.BreakKind;
import com.ledgerline.reconciliation.domain.FileKind;
import com.ledgerline.reconciliation.domain.FileStatus;
import com.ledgerline.reconciliation.domain.InboundFile;
import com.ledgerline.reconciliation.domain.ReconciliationBreak;
import com.ledgerline.reconciliation.domain.ReconciliationErrorCode;
import com.ledgerline.reconciliation.domain.Resolution;
import com.ledgerline.security.ApiKeyPrincipal;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.media.Schema;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import jakarta.validation.constraints.NotNull;
import jakarta.validation.constraints.Size;
import java.io.IOException;
import java.io.UncheckedIOException;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.time.LocalDate;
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
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RequestPart;
import org.springframework.web.bind.annotation.RestController;
import org.springframework.web.multipart.MultipartFile;

@RestController
@Tag(name = "Reconciliation")
class ReconciliationController {

  private static final int MAX_LIMIT = 500;
  private static final String FILE_CURSOR = "if1.";
  private static final String BREAK_CURSOR = "rb1.";

  private final InboundFileService intake;
  private final ReconciliationQueryService queries;
  private final BreakService breaks;

  ReconciliationController(
      InboundFileService intake, ReconciliationQueryService queries, BreakService breaks) {
    this.intake = intake;
    this.queries = queries;
    this.breaks = breaks;
  }

  @Schema(name = "InboundFileJob")
  record JobResponse(
      long executionId,
      String status,
      @Schema(description = "Why the job failed, when it did") String failure) {}

  @Schema(name = "InboundFile")
  record InboundFileResponse(
      UUID id,
      UUID ledgerId,
      @Schema(allowableValues = {"SETTLEMENT_REPORT", "PAYOUT_STATUS", "BANK_STATEMENT"})
          String kind,
      String source,
      String sha256,
      String fileName,
      int sizeBytes,
      @Schema(allowableValues = {"RECEIVED", "PARSED", "RECONCILED", "REJECTED"}) String status,
      String currency,
      String businessDate,
      String formatVersion,
      Integer lineCount,
      @Schema(
              description =
                  "The file's total in minor units: net for a settlement report, paid"
                      + " plus returned for a status file, credits less debits for a statement")
          Long totalMinor,
      String reference,
      UUID payoutFileId,
      Long openingBalanceMinor,
      Long closingBalanceMinor,
      String rejectReason,
      String rejectDetail,
      String receivedAt,
      UUID receivedBy,
      String parsedAt,
      String reconciledAt,
      String rejectedAt,
      @Schema(description = "The file's last job run, when it has one") JobResponse job) {}

  @Schema(name = "InboundFilePage")
  record InboundFilePage(List<InboundFileResponse> files, String nextCursor) {}

  @Schema(name = "ReconciliationBreak")
  record BreakResponse(
      UUID id,
      UUID ledgerId,
      String currency,
      String fileKind,
      String kind,
      UUID fileId,
      UUID lineId,
      String subjectType,
      UUID subjectId,
      Long expectedMinor,
      Long actualMinor,
      String detail,
      @Schema(allowableValues = {"OPEN", "RESOLVED"}) String status,
      @Schema(
              allowableValues = {
                "AUTO_TIMING",
                "MATCHED_LATER",
                "WRITTEN_OFF",
                "EXTERNAL_FIX",
                "FALSE_POSITIVE",
                "MATCHED_MANUALLY"
              })
          String resolution,
      String resolutionNote,
      UUID adjustmentTransactionId,
      String openedAt,
      String resolvedAt,
      UUID resolvedBy,
      @Schema(description = "The version of the reconciliation rule set that opened the break.")
          String ruleSetVersion,
      @Schema(
              description =
                  "The executed approval request that wrote the break off or matched it"
                      + " manually")
          UUID approvalRequestId) {}

  @Schema(name = "ReconciliationBreakPage")
  record BreakPage(List<BreakResponse> breaks, String nextCursor) {}

  @Schema(name = "ResolveBreakRequest")
  record ResolveBreakRequest(
      @NotNull
          @Schema(
              description =
                  "EXTERNAL_FIX or FALSE_POSITIVE; WRITTEN_OFF and MATCHED_MANUALLY need an"
                      + " approval request")
          Resolution resolution,
      @NotNull @Size(min = 1, max = 500) String note,
      @Schema(description = "Not accepted: a write-off posts its adjustment through an approval")
          UUID adjustmentTransactionId) {}

  @Schema(name = "ReconciliationSettings")
  record SettingsRequest(@NotNull Boolean requireReconciledSettlement) {}

  @Schema(name = "ReconciliationSettingsView")
  record SettingsResponse(UUID ledgerId, boolean requireReconciledSettlement) {}

  @Schema(name = "ReconciliationSummary")
  record SummaryResponse(
      UUID ledgerId,
      String currency,
      String day,
      List<FileCount> files,
      List<BreakCount> breaks,
      Long bankCashMinor,
      @Schema(description = "Signed sum of the statement lines in open breaks")
          long unrecognizedStatementMinor,
      @Schema(
              description =
                  "Bank cash moved by transactions other than bank reconciliation and"
                      + " adjustments, which no statement confirms")
          long otherCashMovementsMinor) {}

  @Schema(name = "ReconciliationFileCount")
  record FileCount(String kind, String status, long count) {}

  @Schema(name = "ReconciliationBreakCount")
  record BreakCount(String fileKind, String kind, long opened, long resolved, long open) {}

  @Operation(
      operationId = "uploadInboundFile",
      summary = "Upload an inbound file",
      description =
          "Requires scope ledger:admin. Registers a settlement report, payout status file or bank"
              + " statement and runs its job synchronously: whole-file validation, staging of"
              + " every line, then reconciliation. The same bytes are registered once: uploading"
              + " them again returns the existing file with 200 (201 when new). A file failing"
              + " validation is REJECTED with a reason and stages nothing. A settlement report"
              + " whose batch is not closed stays PARSED with a failed job; retry it later. The"
              + " file is untrusted input: printable US-ASCII, LF line endings, no quotes, bounded"
              + " size, line length and line count. See RECONCILIATION.md.")
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/inbound-files",
      consumes = MediaType.MULTIPART_FORM_DATA_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<InboundFileResponse> upload(
      @PathVariable UUID ledgerId,
      @RequestParam FileKind kind,
      @Parameter(description = "Processor integration code or bank code") @RequestParam
          String source,
      @RequestPart("file") MultipartFile file,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    byte[] content;
    try {
      content = file.getBytes();
    } catch (IOException e) {
      throw new UncheckedIOException(e);
    }
    Submission s =
        intake.submit(
            LedgerId.of(ledgerId),
            kind,
            source,
            file.getOriginalFilename(),
            content,
            PrincipalId.of(principal.keyId()));
    return ResponseEntity.status(s.created() ? HttpStatus.CREATED : HttpStatus.OK)
        .body(view(s.file(), s.job()));
  }

  @Operation(
      operationId = "listInboundFiles",
      summary = "List a ledger's inbound files",
      description = "Requires scope ledger:read. Oldest first; keyset pagination.")
  @GetMapping(
      path = "/v1/ledgers/{ledgerId}/inbound-files",
      produces = MediaType.APPLICATION_JSON_VALUE)
  InboundFilePage files(
      @PathVariable UUID ledgerId,
      @RequestParam(required = false) FileKind kind,
      @RequestParam(required = false) FileStatus status,
      @RequestParam(defaultValue = "100") int limit,
      @RequestParam(required = false) String cursor,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    int n = limit(limit);
    Optional<String[]> after = Optional.ofNullable(cursor).map(c -> decode(FILE_CURSOR, c));
    List<InboundFile> page =
        queries.files(
            LedgerId.of(ledgerId),
            Optional.ofNullable(kind),
            Optional.ofNullable(status),
            after.map(p -> Instant.parse(p[0])),
            after.map(p -> UUID.fromString(p[1])),
            n + 1);
    List<InboundFile> shown = page.size() > n ? page.subList(0, n) : page;
    String next =
        page.size() > n
            ? encode(FILE_CURSOR, shown.getLast().receivedAt() + "|" + shown.getLast().id())
            : null;
    return new InboundFilePage(shown.stream().map(f -> view(f, Optional.empty())).toList(), next);
  }

  @Operation(
      operationId = "getInboundFile",
      summary = "Get an inbound file",
      description = "Requires scope ledger:read. Includes the file's last job run.")
  @GetMapping(
      path = "/v1/ledgers/{ledgerId}/inbound-files/{fileId}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  InboundFileResponse file(
      @PathVariable UUID ledgerId,
      @PathVariable UUID fileId,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    return view(intake.file(LedgerId.of(ledgerId), fileId), intake.lastJob(fileId));
  }

  @Operation(
      operationId = "reconcileInboundFile",
      summary = "Run an unfinished file's job again",
      description =
          "Requires scope ledger:admin. Resumes the job of a RECEIVED or PARSED file at the step"
              + " that failed; does nothing for a RECONCILED or REJECTED file.")
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/inbound-files/{fileId}/reconcile",
      produces = MediaType.APPLICATION_JSON_VALUE)
  InboundFileResponse reconcile(
      @PathVariable UUID ledgerId,
      @PathVariable UUID fileId,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    Submission s = intake.retry(LedgerId.of(ledgerId), fileId);
    return view(s.file(), s.job());
  }

  @Operation(
      operationId = "listReconciliationBreaks",
      summary = "List a ledger's reconciliation breaks",
      description = "Requires scope ledger:read. Oldest first; keyset pagination.")
  @GetMapping(
      path = "/v1/ledgers/{ledgerId}/reconciliation-breaks",
      produces = MediaType.APPLICATION_JSON_VALUE)
  BreakPage breaks(
      @PathVariable UUID ledgerId,
      @RequestParam(required = false) Boolean open,
      @RequestParam(required = false) FileKind fileKind,
      @RequestParam(required = false) BreakKind kind,
      @RequestParam(required = false) String currency,
      @RequestParam(required = false) UUID fileId,
      @RequestParam(defaultValue = "100") int limit,
      @RequestParam(required = false) String cursor,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    int n = limit(limit);
    Optional<String[]> after = Optional.ofNullable(cursor).map(c -> decode(BREAK_CURSOR, c));
    List<ReconciliationBreak> page =
        queries.breaks(
            LedgerId.of(ledgerId),
            new BreakFilter(
                Optional.ofNullable(open),
                Optional.ofNullable(fileKind),
                Optional.ofNullable(kind),
                Optional.ofNullable(currency),
                Optional.ofNullable(fileId)),
            after.map(p -> Instant.parse(p[0])),
            after.map(p -> UUID.fromString(p[1])),
            n + 1);
    List<ReconciliationBreak> shown = page.size() > n ? page.subList(0, n) : page;
    String next =
        page.size() > n
            ? encode(BREAK_CURSOR, shown.getLast().openedAt() + "|" + shown.getLast().id())
            : null;
    return new BreakPage(shown.stream().map(ReconciliationController::view).toList(), next);
  }

  @Operation(
      operationId = "getReconciliationBreak",
      summary = "Get a reconciliation break",
      description = "Requires scope ledger:read.")
  @GetMapping(
      path = "/v1/ledgers/{ledgerId}/reconciliation-breaks/{breakId}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  BreakResponse breakOf(
      @PathVariable UUID ledgerId,
      @PathVariable UUID breakId,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    return view(queries.breakOf(LedgerId.of(ledgerId), breakId));
  }

  @Operation(
      operationId = "resolveReconciliationBreak",
      summary = "Resolve a reconciliation break",
      description =
          "Requires scope ledger:admin. EXTERNAL_FIX and FALSE_POSITIVE move no money."
              + " WRITTEN_OFF and MATCHED_MANUALLY are recorded only by approving a WRITE_OFF or"
              + " MANUAL_MATCH approval request; here they are 422 RESOLUTION_REQUIRES_APPROVAL. A"
              + " resolved break is final: resolving it again the same way returns it unchanged,"
              + " any other way is 409 BREAK_ALREADY_RESOLVED.")
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/reconciliation-breaks/{breakId}/resolve",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  BreakResponse resolve(
      @PathVariable UUID ledgerId,
      @PathVariable UUID breakId,
      @Valid @RequestBody ResolveBreakRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    return view(
        breaks.resolve(
            ledgerId,
            breakId,
            request.resolution(),
            request.note(),
            Optional.ofNullable(request.adjustmentTransactionId()),
            PrincipalId.of(principal.keyId())));
  }

  @Operation(
      operationId = "getReconciliationSummary",
      summary = "Get a day's reconciliation summary",
      description =
          "Requires scope ledger:read. Files of the business date by kind and status, breaks"
              + " opened and resolved that day (UTC) and still open by kind, the bank cash"
              + " balance, the statement lines in open breaks, and cash moved outside"
              + " reconciliation.")
  @GetMapping(
      path = "/v1/ledgers/{ledgerId}/reconciliation-summary",
      produces = MediaType.APPLICATION_JSON_VALUE)
  SummaryResponse summary(
      @PathVariable UUID ledgerId,
      @RequestParam String currency,
      @RequestParam LocalDate date,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    if (!currency.matches("^[A-Z]{3}$")) {
      throw ApiException.badRequest("INVALID_CURRENCY", "currency must be an ISO 4217 code");
    }
    DailySummary s = queries.summary(LedgerId.of(ledgerId), currency, date);
    return new SummaryResponse(
        ledgerId,
        s.currency(),
        s.day().toString(),
        s.files().stream().map(f -> new FileCount(f.kind(), f.status(), f.count())).toList(),
        s.breaks().stream()
            .map(b -> new BreakCount(b.fileKind(), b.kind(), b.opened(), b.resolved(), b.open()))
            .toList(),
        s.bankCashMinor().isPresent() ? s.bankCashMinor().getAsLong() : null,
        s.unrecognizedStatementMinor(),
        s.otherCashMovementsMinor());
  }

  @Operation(
      operationId = "getReconciliationSettings",
      summary = "Get a ledger's reconciliation settings",
      description = "Requires scope ledger:read.")
  @GetMapping(
      path = "/v1/ledgers/{ledgerId}/reconciliation-settings",
      produces = MediaType.APPLICATION_JSON_VALUE)
  SettingsResponse settings(
      @PathVariable UUID ledgerId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    return new SettingsResponse(
        ledgerId, queries.requireReconciledSettlement(LedgerId.of(ledgerId)));
  }

  @Operation(
      operationId = "putReconciliationSettings",
      summary = "Set a ledger's reconciliation settings",
      description =
          "Requires scope ledger:admin. With requireReconciledSettlement, card items become"
              + " payable to merchants only once the bank deposit of their settlement batch is"
              + " matched; the database enforces it when payout items are recorded.")
  @PutMapping(
      path = "/v1/ledgers/{ledgerId}/reconciliation-settings",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  SettingsResponse putSettings(
      @PathVariable UUID ledgerId,
      @Valid @RequestBody SettingsRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerAccess.require(principal, LedgerId.of(ledgerId), "ledger");
    return new SettingsResponse(
        ledgerId,
        queries.setRequireReconciledSettlement(
            LedgerId.of(ledgerId),
            request.requireReconciledSettlement(),
            PrincipalId.of(principal.keyId())));
  }

  static HttpStatus statusOf(ReconciliationErrorCode code) {
    return switch (code) {
      case INBOUND_FILE_NOT_FOUND, BREAK_NOT_FOUND, CANDIDATE_NOT_FOUND -> HttpStatus.NOT_FOUND;
      case RECONCILIATION_NOT_READY, RECONCILIATION_JOB_RUNNING, BREAK_ALREADY_RESOLVED ->
          HttpStatus.CONFLICT;
      case INBOUND_FILE_TOO_LARGE -> HttpStatus.CONTENT_TOO_LARGE;
      case INVALID_INBOUND_FILE,
          INVALID_BREAK_RESOLUTION,
          RESOLUTION_REQUIRES_APPROVAL,
          MANUAL_MATCH_NOT_POSSIBLE ->
          HttpStatus.UNPROCESSABLE_CONTENT;
    };
  }

  private static int limit(int limit) {
    if (limit < 1 || limit > MAX_LIMIT) {
      throw ApiException.badRequest("INVALID_LIMIT", "limit must be between 1 and " + MAX_LIMIT);
    }
    return limit;
  }

  private static String encode(String prefix, String raw) {
    return prefix
        + Base64.getUrlEncoder()
            .withoutPadding()
            .encodeToString(raw.getBytes(StandardCharsets.UTF_8));
  }

  private static String[] decode(String prefix, String cursor) {
    try {
      if (!cursor.startsWith(prefix)) {
        throw new IllegalArgumentException();
      }
      String[] parts =
          new String(
                  Base64.getUrlDecoder().decode(cursor.substring(prefix.length())),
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

  private static InboundFileResponse view(InboundFile f, Optional<JobRun> job) {
    return new InboundFileResponse(
        f.id(),
        f.ledgerId(),
        f.kind().name(),
        f.source(),
        f.sha256(),
        f.fileName().orElse(null),
        f.sizeBytes(),
        f.status().name(),
        f.currency().orElse(null),
        f.businessDate().map(LocalDate::toString).orElse(null),
        f.formatVersion().orElse(null),
        f.lineCount().orElse(null),
        f.totalMinor().isPresent() ? f.totalMinor().getAsLong() : null,
        f.reference().orElse(null),
        f.payoutFileId().orElse(null),
        f.openingBalanceMinor().isPresent() ? f.openingBalanceMinor().getAsLong() : null,
        f.closingBalanceMinor().isPresent() ? f.closingBalanceMinor().getAsLong() : null,
        f.rejectReason().map(Enum::name).orElse(null),
        f.rejectDetail().orElse(null),
        f.receivedAt().toString(),
        f.receivedBy(),
        f.parsedAt().map(Instant::toString).orElse(null),
        f.reconciledAt().map(Instant::toString).orElse(null),
        f.rejectedAt().map(Instant::toString).orElse(null),
        job.map(j -> new JobResponse(j.executionId(), j.status(), j.failure().orElse(null)))
            .orElse(null));
  }

  private static BreakResponse view(ReconciliationBreak b) {
    return new BreakResponse(
        b.id(),
        b.ledgerId(),
        b.currency(),
        b.fileKind().name(),
        b.kind().name(),
        b.fileId().orElse(null),
        b.lineId().orElse(null),
        b.subjectType().name(),
        b.subjectId().orElse(null),
        b.expectedMinor().isPresent() ? b.expectedMinor().getAsLong() : null,
        b.actualMinor().isPresent() ? b.actualMinor().getAsLong() : null,
        b.detail().orElse(null),
        b.open() ? "OPEN" : "RESOLVED",
        b.resolution().map(Enum::name).orElse(null),
        b.resolutionNote().orElse(null),
        b.adjustmentTransactionId().orElse(null),
        b.openedAt().toString(),
        b.resolvedAt().map(Instant::toString).orElse(null),
        b.resolvedBy().orElse(null),
        b.ruleSetVersion(),
        b.approvalRequestId().orElse(null));
  }
}
