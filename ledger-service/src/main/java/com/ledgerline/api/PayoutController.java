package com.ledgerline.api;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payouts.application.PayoutJobService;
import com.ledgerline.payouts.application.PayoutJobService.JobView;
import com.ledgerline.payouts.application.PayoutJobService.Kind;
import com.ledgerline.payouts.application.PayoutOutcomeService;
import com.ledgerline.payouts.application.PayoutQueryService;
import com.ledgerline.payouts.application.PayoutQueryService.FileContent;
import com.ledgerline.payouts.application.PayoutQueryService.PayoutBalance;
import com.ledgerline.payouts.application.PayoutSettingsService;
import com.ledgerline.payouts.application.PayoutSettingsService.SettingsCommand;
import com.ledgerline.payouts.domain.Payout;
import com.ledgerline.payouts.domain.PayoutCursor;
import com.ledgerline.payouts.domain.PayoutErrorCode;
import com.ledgerline.payouts.domain.PayoutFilter;
import com.ledgerline.payouts.domain.PayoutItem;
import com.ledgerline.payouts.domain.PayoutMerchant;
import com.ledgerline.payouts.domain.PayoutSchedule;
import com.ledgerline.payouts.domain.PayoutSettings;
import com.ledgerline.payouts.domain.PayoutStatus;
import com.ledgerline.payouts.domain.ReturnReason;
import com.ledgerline.security.ApiKeyPrincipal;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.time.DayOfWeek;
import java.time.LocalDate;
import java.util.Base64;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.http.HttpHeaders;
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
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "Payouts")
class PayoutController {

  private static final int DEFAULT_PAGE_SIZE = 50;
  private static final int MAX_PAGE_SIZE = 200;
  private static final int DEFAULT_ITEMS = 100;
  private static final int MAX_ITEMS = 500;
  private static final String PAYOUT_CURSOR = "po1.";
  private static final String ITEM_CURSOR = "pi1.";

  private final PayoutSettingsService settings;
  private final PayoutQueryService queries;
  private final PayoutOutcomeService outcomes;
  private final PayoutJobService jobs;
  private final ResourceLookup resources;
  private final MoneyFormat money;

  PayoutController(
      PayoutSettingsService settings,
      PayoutQueryService queries,
      PayoutOutcomeService outcomes,
      PayoutJobService jobs,
      ResourceLookup resources,
      MoneyFormat money) {
    this.settings = settings;
    this.queries = queries;
    this.outcomes = outcomes;
    this.jobs = jobs;
    this.resources = resources;
    this.money = money;
  }

  @Operation(
      operationId = "putPayoutSettings",
      summary = "Set a merchant's payout settings",
      description =
          "Requires scope ledger:admin. Creates or replaces the settings; later assemblies use"
              + " them, payouts already made keep their destination. The destination is a"
              + " synthetic token plus its last four digits; account and routing numbers are"
              + " rejected. The merchant is the natural key, so a repeated request leaves the"
              + " same settings.")
  @PutMapping(
      path = "/v1/merchants/{merchantId}/payout-settings",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  PayoutSettingsResponse putSettings(
      @PathVariable UUID merchantId,
      @Valid @RequestBody PayoutSettingsRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    PayoutMerchant merchant = merchant(principal, merchantId);
    Long minimum = null;
    if (request.minimumPayout() != null) {
      Money parsed = money.parse(request.minimumPayout());
      if (!parsed.currency().equals(merchant.currency())) {
        throw ApiException.badRequest(
            "INVALID_PARAMETER", "minimumPayout must be in the merchant's currency");
      }
      minimum = parsed.amountMinor();
    }
    PayoutSettings saved =
        settings.save(
            merchantId,
            new SettingsCommand(
                PayoutSchedule.valueOf(request.schedule()),
                request.weeklyDay() == null ? null : DayOfWeek.valueOf(request.weeklyDay()),
                request.calendarCode(),
                request.payoutLagBusinessDays() == null ? 0 : request.payoutLagBusinessDays(),
                minimum,
                request.destinationToken(),
                request.destinationLast4(),
                request.payoutsEnabled(),
                request.walletHoldBusinessDays() == null ? 2 : request.walletHoldBusinessDays()),
            PrincipalId.of(principal.keyId()));
    return view(saved);
  }

  @Operation(
      operationId = "getPayoutSettings",
      summary = "Get a merchant's payout settings",
      description = "Requires ledger:admin.")
  @GetMapping(
      path = "/v1/merchants/{merchantId}/payout-settings",
      produces = MediaType.APPLICATION_JSON_VALUE)
  PayoutSettingsResponse settings(
      @PathVariable UUID merchantId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    merchant(principal, merchantId);
    return view(
        settings.find(merchantId).orElseThrow(() -> ApiException.notFound("payout settings")));
  }

  @Operation(
      operationId = "getPayoutBalance",
      summary = "Get what a merchant is owed",
      description =
          "Requires scope ledger:read. Unpaid payable items eligible now, unpaid items awaiting"
              + " eligibility, and payouts in transit.")
  @GetMapping(
      path = "/v1/merchants/{merchantId}/payout-balance",
      produces = MediaType.APPLICATION_JSON_VALUE)
  PayoutBalanceResponse balance(
      @PathVariable UUID merchantId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    PayoutBalance b = queries.balance(merchant(principal, merchantId));
    CurrencyCode currency = b.merchant().currency();
    return new PayoutBalanceResponse(
        b.merchant().merchantId(),
        b.merchant().ledgerId(),
        money.format(b.eligibleMinor(), currency),
        b.eligibleItems(),
        money.format(b.pendingMinor(), currency),
        b.pendingItems(),
        money.format(b.inTransitMinor(), currency),
        b.settings().map(PayoutSettings::payoutsEnabled).orElse(false));
  }

  @Operation(
      operationId = "listPayouts",
      summary = "List a ledger's payouts",
      description =
          "Requires scope ledger:read. Ordered by payout date then id, keyset paginated; filters"
              + " by merchant, status and an inclusive payout date range.")
  @GetMapping(path = "/v1/ledgers/{ledgerId}/payouts", produces = MediaType.APPLICATION_JSON_VALUE)
  PayoutListResponse list(
      @PathVariable UUID ledgerId,
      @RequestParam(required = false) UUID merchant,
      @Parameter(description = "CREATED, SUBMITTED, PAID, RETURNED or CANCELED")
          @RequestParam(required = false)
          String status,
      @RequestParam(required = false) LocalDate from,
      @RequestParam(required = false) LocalDate to,
      @Parameter(description = "Opaque cursor from a previous page") @RequestParam(required = false)
          String cursor,
      @Parameter(description = "Page size, 1 to 200") @RequestParam(required = false) Integer limit,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId ledger = resources.ledger(principal, ledgerId);
    int size = pageSize(limit, DEFAULT_PAGE_SIZE, MAX_PAGE_SIZE);
    Optional<PayoutCursor> after = Optional.ofNullable(cursor).map(c -> decodePayout(c, ledgerId));
    List<Payout> page =
        queries.list(
            ledger,
            new PayoutFilter(merchant, status == null ? null : status(status), from, to),
            after,
            size + 1);
    List<Payout> payouts = page.size() > size ? page.subList(0, size) : page;
    String next =
        page.size() > size
            ? encode(
                PAYOUT_CURSOR,
                ledgerId + "|" + payouts.getLast().payoutDate() + "|" + payouts.getLast().id())
            : null;
    return new PayoutListResponse(
        ledgerId, payouts.stream().map(p -> view(p, null, null)).toList(), next);
  }

  @Operation(
      operationId = "getPayout",
      summary = "Get a payout with its items",
      description = "Requires scope ledger:read. Items in id order, keyset paginated.")
  @GetMapping(path = "/v1/payouts/{payoutId}", produces = MediaType.APPLICATION_JSON_VALUE)
  PayoutResponse payout(
      @PathVariable UUID payoutId,
      @Parameter(description = "Opaque cursor from a previous read of this payout")
          @RequestParam(required = false)
          String itemsCursor,
      @Parameter(description = "Items per page, 1 to 500") @RequestParam(required = false)
          Integer itemsLimit,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    Payout payout = payout(principal, payoutId);
    int size = pageSize(itemsLimit, DEFAULT_ITEMS, MAX_ITEMS);
    Optional<UUID> after = Optional.ofNullable(itemsCursor).map(c -> decodeItem(c, payoutId));
    List<PayoutItem> page = queries.items(payoutId, after, size + 1);
    List<PayoutItem> items = page.size() > size ? page.subList(0, size) : page;
    String next =
        page.size() > size ? encode(ITEM_CURSOR, payoutId + "|" + items.getLast().id()) : null;
    return view(payout, items, next);
  }

  @Operation(
      operationId = "markPayoutPaid",
      summary = "Record that the bank paid a payout",
      description =
          "Requires scope ledger:admin. SUBMITTED to PAID; no posting, since the cash movement is"
              + " confirmed by bank statement reconciliation. Repeating it on a PAID payout"
              + " returns the payout unchanged (200); any other status is rejected with 409"
              + " INVALID_PAYOUT_TRANSITION.")
  @PostMapping(path = "/v1/payouts/{payoutId}/paid", produces = MediaType.APPLICATION_JSON_VALUE)
  PayoutResponse paid(
      @PathVariable UUID payoutId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    Payout p = payout(principal, payoutId);
    return view(
        outcomes
            .markPaid(LedgerId.of(p.ledgerId()), payoutId, PrincipalId.of(principal.keyId()))
            .payout(),
        null,
        null);
  }

  @Operation(
      operationId = "markPayoutReturned",
      summary = "Record that the bank returned a payout",
      description =
          "Requires scope ledger:admin. SUBMITTED to RETURNED: posts the PAYOUT_REVERSAL and"
              + " releases the payout's items, which the next assembly pays again. Repeating it"
              + " with the same reason returns the payout unchanged (200); any other transition"
              + " is rejected with 409 INVALID_PAYOUT_TRANSITION.")
  @PostMapping(
      path = "/v1/payouts/{payoutId}/returned",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  PayoutResponse returned(
      @PathVariable UUID payoutId,
      @Valid @RequestBody ReturnPayoutRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    Payout p = payout(principal, payoutId);
    return view(
        outcomes
            .markReturned(
                LedgerId.of(p.ledgerId()),
                payoutId,
                ReturnReason.valueOf(request.reason()),
                PrincipalId.of(principal.keyId()))
            .payout(),
        null,
        null);
  }

  @Operation(
      operationId = "cancelPayout",
      summary = "Cancel a payout before it is submitted",
      description =
          "Requires scope ledger:admin. CREATED to CANCELED: posts the PAYOUT_REVERSAL and"
              + " releases the payout's items. A submitted payout cannot be canceled (409"
              + " INVALID_PAYOUT_TRANSITION); repeating it on a CANCELED payout returns it (200).")
  @PostMapping(path = "/v1/payouts/{payoutId}/cancel", produces = MediaType.APPLICATION_JSON_VALUE)
  PayoutResponse cancel(
      @PathVariable UUID payoutId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    Payout p = payout(principal, payoutId);
    return view(
        outcomes
            .cancel(LedgerId.of(p.ledgerId()), payoutId, PrincipalId.of(principal.keyId()))
            .payout(),
        null,
        null);
  }

  @Operation(
      operationId = "launchPayoutJob",
      summary = "Run a payout job",
      description =
          "Requires scope ledger:admin. ASSEMBLY assembles the payout of every merchant whose"
              + " schedule makes payoutDate a payout date; FILE records the date's next payout"
              + " file with every CREATED payout, submits them and writes the file. Runs"
              + " synchronously. The date is the natural idempotency key of an assembly: a"
              + " completed one is not run again (alreadyComplete, 200). A FILE job resumes the"
              + " date's last file job if it did not complete, and is rejected with 422"
              + " INVALID_PAYOUT_JOB when there is nothing to submit. A future payout date is"
              + " rejected with 422 INVALID_PAYOUT_JOB, and a launch while a job of the same"
              + " date runs with 409 PAYOUT_JOB_RUNNING. 201 when an execution ran.")
  @PostMapping(
      path = "/v1/payout-jobs",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<PayoutJobResponse> launch(
      @Valid @RequestBody PayoutJobRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId ledger = resources.ledger(principal, request.ledgerId());
    CurrencyCode currency = CurrencyCode.of(request.currency());
    PrincipalId by = PrincipalId.of(principal.keyId());
    JobView job =
        Kind.valueOf(request.job()) == Kind.ASSEMBLY
            ? jobs.launchAssembly(ledger, currency, request.payoutDate(), by)
            : jobs.launchFile(ledger, currency, request.payoutDate(), by);
    if (job.alreadyComplete()) {
      return ResponseEntity.ok(view(job));
    }
    return ResponseEntity.created(URI.create("/v1/payout-jobs/" + job.executionId()))
        .body(view(job));
  }

  @Operation(
      operationId = "getPayoutJob",
      summary = "Get a payout job execution",
      description = "Requires scope ledger:admin.")
  @GetMapping(path = "/v1/payout-jobs/{executionId}", produces = MediaType.APPLICATION_JSON_VALUE)
  PayoutJobResponse job(
      @PathVariable long executionId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    JobView job = jobs.status(executionId);
    LedgerAccess.require(principal, job.ledgerId(), "payout job");
    return view(job);
  }

  @Operation(
      operationId = "restartPayoutJob",
      summary = "Restart a failed payout job",
      description =
          "Requires scope ledger:admin. Runs the job again from where it failed. An execution"
              + " still marked running whose process ended is marked failed first. A completed"
              + " execution is rejected with 409 PAYOUT_JOB_NOT_RESTARTABLE, and one that a"
              + " process still runs with 409 PAYOUT_JOB_RUNNING.")
  @PostMapping(
      path = "/v1/payout-jobs/{executionId}/restart",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<PayoutJobResponse> restart(
      @PathVariable long executionId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    JobView failed = jobs.status(executionId);
    LedgerAccess.require(principal, failed.ledgerId(), "payout job");
    JobView job = jobs.restart(executionId);
    return ResponseEntity.created(URI.create("/v1/payout-jobs/" + job.executionId()))
        .body(view(job));
  }

  @Operation(
      operationId = "getPayoutFile",
      summary = "Download a payout file",
      description =
          "Requires scope ledger:admin. The file rendered again from the database; its bytes are"
              + " identical to the file written when it was recorded, and its SHA-256 is in the"
              + " X-Payout-File-Sha256 header. The format is synthetic (see PAYOUTS.md).")
  @GetMapping(path = "/v1/payout-files/{fileId}", produces = "text/csv")
  ResponseEntity<byte[]> file(
      @PathVariable UUID fileId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    FileContent file = queries.file(fileLedger(principal, fileId), fileId);
    return ResponseEntity.ok()
        .contentType(new MediaType("text", "csv", StandardCharsets.US_ASCII))
        .header(HttpHeaders.CONTENT_DISPOSITION, "attachment; filename=\"" + file.name() + "\"")
        .header("X-Payout-File-Sha256", file.file().sha256())
        .body(file.content());
  }

  private LedgerId fileLedger(ApiKeyPrincipal principal, UUID fileId) {
    LedgerId ledger = LedgerId.of(queries.fileLedger(fileId));
    LedgerAccess.require(principal, ledger, "payout file");
    return ledger;
  }

  private PayoutMerchant merchant(ApiKeyPrincipal principal, UUID merchantId) {
    PayoutMerchant merchant = settings.merchant(merchantId);
    LedgerAccess.require(principal, LedgerId.of(merchant.ledgerId()), "merchant");
    return merchant;
  }

  private Payout payout(ApiKeyPrincipal principal, UUID payoutId) {
    Payout payout = queries.payout(payoutId);
    LedgerAccess.require(principal, LedgerId.of(payout.ledgerId()), "payout");
    return payout;
  }

  private PayoutSettingsResponse view(PayoutSettings s) {
    return new PayoutSettingsResponse(
        s.merchantId(),
        s.ledgerId(),
        s.currency().value(),
        s.schedule().name(),
        s.weeklyDay() == null ? null : s.weeklyDay().name(),
        s.calendarCode(),
        s.payoutLagBusinessDays(),
        money.format(s.minimumPayoutMinor(), s.currency()),
        s.destination().last4(),
        s.payoutsEnabled(),
        s.walletHoldBusinessDays(),
        s.destinationStatus().name());
  }

  private PayoutResponse view(Payout p, List<PayoutItem> items, String nextItemsCursor) {
    return new PayoutResponse(
        p.id(),
        p.ledgerId(),
        p.merchantId(),
        p.status().name(),
        money.format(p.amountMinor(), p.currency()),
        p.itemCount(),
        p.payoutDate(),
        p.expectedArrivalDate(),
        p.destinationLast4(),
        p.payoutTransactionId(),
        p.reversalTransactionId().orElse(null),
        p.payoutFileId().orElse(null),
        p.returnReason().map(Enum::name).orElse(null),
        p.createdAt(),
        p.submittedAt().orElse(null),
        p.paidAt().orElse(null),
        p.returnedAt().orElse(null),
        p.canceledAt().orElse(null),
        items == null
            ? null
            : items.stream()
                .map(i ->
                    new PayoutResponse.Item(
                        i.id(),
                        i.sourceTransactionId(),
                        i.movement().name(),
                        money.format(i.merchantAmountMinor(), p.currency()),
                        i.active()))
                .toList(),
        nextItemsCursor);
  }

  private static PayoutJobResponse view(JobView job) {
    return new PayoutJobResponse(
        job.executionId(),
        job.instanceId(),
        job.kind().name(),
        job.status(),
        job.exitCode(),
        job.exitDescription(),
        job.ledgerId().value(),
        job.currency().value(),
        job.payoutDate(),
        job.fileSequence().orElse(null),
        job.payoutFileId().orElse(null),
        job.startedAt().orElse(null),
        job.endedAt().orElse(null),
        job.steps().stream()
            .map(s ->
                new SettlementJobResponse.Step(
                    s.name(),
                    s.status(),
                    s.readCount(),
                    s.writeCount(),
                    s.commitCount(),
                    s.rollbackCount()))
            .toList(),
        job.alreadyComplete());
  }

  private static PayoutStatus status(String status) {
    try {
      return PayoutStatus.valueOf(status);
    } catch (IllegalArgumentException e) {
      throw ApiException.badRequest(
          "INVALID_PARAMETER", "status must be CREATED, SUBMITTED, PAID, RETURNED or CANCELED");
    }
  }

  private static int pageSize(Integer requested, int fallback, int max) {
    int size = requested == null ? fallback : requested;
    if (size < 1 || size > max) {
      throw ApiException.badRequest("INVALID_PARAMETER", "limit must be between 1 and " + max);
    }
    return size;
  }

  private static String encode(String prefix, String raw) {
    return prefix
        + Base64.getUrlEncoder()
            .withoutPadding()
            .encodeToString(raw.getBytes(StandardCharsets.UTF_8));
  }

  private static String[] decode(String prefix, String cursor, int parts) {
    if (!cursor.startsWith(prefix)) {
      throw new IllegalArgumentException();
    }
    String raw =
        new String(
            Base64.getUrlDecoder().decode(cursor.substring(prefix.length())),
            StandardCharsets.UTF_8);
    String[] split = raw.split("\\|");
    if (split.length != parts) {
      throw new IllegalArgumentException();
    }
    return split;
  }

  private static PayoutCursor decodePayout(String cursor, UUID ledgerId) {
    try {
      String[] p = decode(PAYOUT_CURSOR, cursor, 3);
      if (!UUID.fromString(p[0]).equals(ledgerId)) {
        throw new IllegalArgumentException();
      }
      return new PayoutCursor(LocalDate.parse(p[1]), UUID.fromString(p[2]));
    } catch (RuntimeException e) {
      throw ApiException.badRequest("INVALID_CURSOR", "the cursor is not valid for this listing");
    }
  }

  private static UUID decodeItem(String cursor, UUID payoutId) {
    try {
      String[] p = decode(ITEM_CURSOR, cursor, 2);
      if (!UUID.fromString(p[0]).equals(payoutId)) {
        throw new IllegalArgumentException();
      }
      return UUID.fromString(p[1]);
    } catch (RuntimeException e) {
      throw ApiException.badRequest("INVALID_CURSOR", "the cursor is not valid for this payout");
    }
  }

  static HttpStatus statusOf(PayoutErrorCode code) {
    return switch (code) {
      case MERCHANT_NOT_FOUND,
          PAYOUT_SETTINGS_NOT_FOUND,
          CALENDAR_NOT_FOUND,
          PAYOUT_NOT_FOUND,
          PAYOUT_FILE_NOT_FOUND,
          PAYOUT_JOB_NOT_FOUND,
          PAYOUT_INCIDENT_NOT_FOUND ->
          HttpStatus.NOT_FOUND;
      case INVALID_PAYOUT_TRANSITION,
          PAYOUT_JOB_RUNNING,
          PAYOUT_JOB_NOT_RESTARTABLE,
          INSUFFICIENT_MERCHANT_BALANCE ->
          HttpStatus.CONFLICT;
      case INVALID_PAYOUT_SETTINGS, INVALID_PAYOUT_JOB -> HttpStatus.UNPROCESSABLE_CONTENT;
      case PAYOUT_INTEGRITY_VIOLATION -> HttpStatus.INTERNAL_SERVER_ERROR;
    };
  }
}
