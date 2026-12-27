package com.ledgerline.api;

import static com.ledgerline.api.AdminAccess.requireUnrestricted;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.security.ApiKeyPrincipal;
import com.ledgerline.settlement.application.SettlementAdminService;
import com.ledgerline.settlement.application.SettlementAdminService.CalendarView;
import com.ledgerline.settlement.application.SettlementJobService;
import com.ledgerline.settlement.application.SettlementJobService.JobView;
import com.ledgerline.settlement.domain.ProcessorFeeSchedule;
import com.ledgerline.settlement.domain.RefundFeePolicy;
import com.ledgerline.settlement.domain.SettlementBatch;
import com.ledgerline.settlement.domain.SettlementBatchStatus;
import com.ledgerline.settlement.domain.SettlementErrorCode;
import com.ledgerline.settlement.domain.SettlementException;
import com.ledgerline.settlement.domain.SettlementItem;
import com.ledgerline.settlement.domain.SettlementItemKind;
import com.ledgerline.settlement.domain.SettlementTerms;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.format.DateTimeFormatter;
import java.util.Base64;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.DeleteMapping;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.PutMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "Settlement")
class SettlementController {

  private static final int DEFAULT_PAGE_SIZE = 50;
  private static final int MAX_PAGE_SIZE = 200;
  private static final int DEFAULT_ITEMS = 100;
  private static final int MAX_ITEMS = 500;
  private static final String BATCH_CURSOR = "sb1.";
  private static final String ITEM_CURSOR = "si1.";
  private static final DateTimeFormatter CUTOFF = DateTimeFormatter.ofPattern("HH:mm");

  private final SettlementAdminService admin;
  private final SettlementJobService jobs;
  private final ResourceLookup resources;
  private final MoneyFormat money;

  SettlementController(
      SettlementAdminService admin,
      SettlementJobService jobs,
      ResourceLookup resources,
      MoneyFormat money) {
    this.admin = admin;
    this.jobs = jobs;
    this.resources = resources;
    this.money = money;
  }

  @Operation(
      summary = "Create a business calendar",
      description =
          "Requires scope ledger:admin and a key not restricted to a ledger. Calendars are shared"
              + " by all ledgers; their time zone is immutable. A code already used is rejected"
              + " with 409 DUPLICATE_CALENDAR.")
  @PostMapping(
      path = "/v1/business-calendars",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<CalendarResponse> createCalendar(
      @Valid @RequestBody CreateCalendarRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    requireUnrestricted(principal);
    CalendarView calendar =
        admin.createCalendar(request.code(), request.timeZone(), PrincipalId.of(principal.keyId()));
    return ResponseEntity.created(URI.create("/v1/business-calendars/" + request.code()))
        .body(view(calendar));
  }

  @Operation(summary = "Get a business calendar", description = "Requires scope ledger:admin.")
  @GetMapping(path = "/v1/business-calendars/{code}", produces = MediaType.APPLICATION_JSON_VALUE)
  CalendarResponse calendar(
      @PathVariable String code, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    requireUnrestricted(principal);
    return view(admin.calendar(code).orElseThrow(() -> ApiException.notFound("calendar")));
  }

  @Operation(
      summary = "Add or rename a holiday",
      description =
          "Requires scope ledger:admin and an unrestricted key. Settlement dates computed"
              + " afterwards skip the holiday; batches that already exist keep their settlement"
              + " date.")
  @PutMapping(
      path = "/v1/business-calendars/{code}/holidays/{date}",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  CalendarResponse putHoliday(
      @PathVariable String code,
      @PathVariable LocalDate date,
      @Valid @RequestBody PutHolidayRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    requireUnrestricted(principal);
    admin.putHoliday(code, date, request.name(), PrincipalId.of(principal.keyId()));
    return view(admin.calendar(code).orElseThrow());
  }

  @Operation(
      summary = "Remove a holiday",
      description = "Requires scope ledger:admin and an unrestricted key.")
  @DeleteMapping(path = "/v1/business-calendars/{code}/holidays/{date}")
  ResponseEntity<Void> deleteHoliday(
      @PathVariable String code,
      @PathVariable LocalDate date,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    requireUnrestricted(principal);
    admin.deleteHoliday(code, date);
    return ResponseEntity.noContent().build();
  }

  @Operation(
      summary = "Set the settlement terms of an integration for a currency",
      description =
          "Requires scope ledger:admin and an unrestricted key. An item recorded on a business"
              + " day before the cutoff trades that day; otherwise on the next business day. It"
              + " settles settlementLagBusinessDays business days after its trade day. Changes"
              + " apply to items assigned afterwards.")
  @PutMapping(
      path = "/v1/processor-integrations/{code}/settlement-terms/{currency}",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  SettlementTermsResponse putTerms(
      @PathVariable String code,
      @PathVariable String currency,
      @Valid @RequestBody SettlementTermsRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    requireUnrestricted(principal);
    SettlementTerms terms =
        admin.putTerms(
            code,
            currency(currency),
            request.calendar(),
            LocalTime.parse(request.cutoffLocalTime(), CUTOFF),
            request.settlementLagBusinessDays(),
            PrincipalId.of(principal.keyId()));
    return view(code, terms);
  }

  @Operation(
      summary = "Get the settlement terms of an integration for a currency",
      description = "Requires scope ledger:admin.")
  @GetMapping(
      path = "/v1/processor-integrations/{code}/settlement-terms/{currency}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  SettlementTermsResponse terms(
      @PathVariable String code,
      @PathVariable String currency,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    requireUnrestricted(principal);
    return view(code, admin.terms(code, currency(currency)));
  }

  @Operation(
      summary = "Set the processor fee schedule of an integration for a currency",
      description =
          "Requires scope ledger:admin and an unrestricted key. The processor withholds"
              + " round_half_even(|gross| x feeBps / 10000) + feeFixed per item, never more than"
              + " |gross|; refunds follow refundFeePolicy. Each item keeps the fee computed when"
              + " it was assigned to its batch.")
  @PutMapping(
      path = "/v1/processor-integrations/{code}/fee-schedules/{currency}",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  FeeScheduleResponse putFeeSchedule(
      @PathVariable String code,
      @PathVariable String currency,
      @Valid @RequestBody FeeScheduleRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    requireUnrestricted(principal);
    CurrencyCode ccy = currency(currency);
    Money fixed = money.parse(request.feeFixed());
    if (!fixed.currency().equals(ccy) || fixed.isNegative()) {
      throw new SettlementException(
          SettlementErrorCode.INVALID_FEE_SCHEDULE,
          "the fixed fee is a non-negative amount in " + ccy.value());
    }
    ProcessorFeeSchedule schedule =
        admin.putFeeSchedule(
            code,
            ccy,
            request.feeBps(),
            fixed.amountMinor(),
            RefundFeePolicy.valueOf(request.refundFeePolicy()),
            PrincipalId.of(principal.keyId()));
    return view(code, schedule);
  }

  @Operation(
      summary = "Get the processor fee schedule of an integration for a currency",
      description = "Requires scope ledger:admin.")
  @GetMapping(
      path = "/v1/processor-integrations/{code}/fee-schedules/{currency}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  FeeScheduleResponse feeSchedule(
      @PathVariable String code,
      @PathVariable String currency,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    requireUnrestricted(principal);
    return view(code, admin.feeSchedule(code, currency(currency)));
  }

  @Operation(
      summary = "List a ledger's settlement batches",
      description =
          "Requires scope ledger:read. Latest settlement date first; keyset pagination with an"
              + " opaque cursor.")
  @GetMapping(
      path = "/v1/ledgers/{ledgerId}/settlement-batches",
      produces = MediaType.APPLICATION_JSON_VALUE)
  SettlementBatchListResponse batches(
      @PathVariable UUID ledgerId,
      @Parameter(description = "Processor integration code") @RequestParam(required = false)
          String integration,
      @RequestParam(required = false) String currency,
      @Parameter(description = "OPEN or CLOSED") @RequestParam(required = false) String status,
      @Parameter(description = "Earliest settlement date, inclusive")
          @RequestParam(required = false)
          LocalDate from,
      @Parameter(description = "Latest settlement date, inclusive") @RequestParam(required = false)
          LocalDate to,
      @Parameter(description = "Opaque cursor from a previous page") @RequestParam(required = false)
          String cursor,
      @Parameter(description = "Page size, 1 to 200") @RequestParam(required = false) Integer limit,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId ledger = resources.ledger(principal, ledgerId);
    int size = pageSize(limit, DEFAULT_PAGE_SIZE, MAX_PAGE_SIZE);
    Optional<BatchCursor> after = Optional.ofNullable(cursor).map(c -> decodeBatch(c, ledgerId));
    List<SettlementBatch> page =
        admin.batches(
            ledger,
            Optional.ofNullable(integration),
            Optional.ofNullable(currency).map(SettlementController::currency),
            Optional.ofNullable(status).map(SettlementController::status),
            Optional.ofNullable(from),
            Optional.ofNullable(to),
            after.map(BatchCursor::date),
            after.map(BatchCursor::id),
            size + 1);
    List<SettlementBatch> batches = page.size() > size ? page.subList(0, size) : page;
    String next =
        page.size() > size
            ? encode(
                BATCH_CURSOR,
                ledgerId + "|" + batches.getLast().settlementDate() + "|" + batches.getLast().id())
            : null;
    return new SettlementBatchListResponse(
        ledgerId, batches.stream().map(b -> view(b, null, null)).toList(), next);
  }

  @Operation(
      summary = "Get a settlement batch with its items",
      description = "Requires scope ledger:read. Items in id order, keyset paginated.")
  @GetMapping(
      path = "/v1/settlement-batches/{batchId}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  SettlementBatchResponse batch(
      @PathVariable UUID batchId,
      @Parameter(description = "Opaque cursor from a previous read of this batch")
          @RequestParam(required = false)
          String itemsCursor,
      @Parameter(description = "Items per page, 1 to 500") @RequestParam(required = false)
          Integer itemsLimit,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    SettlementBatch batch =
        admin.batch(batchId).orElseThrow(() -> ApiException.notFound("settlement batch"));
    LedgerAccess.require(principal, batch.ledgerId(), "settlement batch");
    int size = pageSize(itemsLimit, DEFAULT_ITEMS, MAX_ITEMS);
    Optional<UUID> after = Optional.ofNullable(itemsCursor).map(c -> decodeItem(c, batchId));
    List<SettlementItem> page = admin.items(batchId, after, size + 1);
    List<SettlementItem> items = page.size() > size ? page.subList(0, size) : page;
    String next =
        page.size() > size ? encode(ITEM_CURSOR, batchId + "|" + items.getLast().id()) : null;
    return view(batch, items, next);
  }

  @Operation(
      summary = "Run the settlement job of a batch",
      description =
          "Requires scope ledger:admin. Assigns the integration's captures and refunds that settle"
              + " on or before settlementDate and are in no batch yet to the batch of that date"
              + " (earlier ones marked late), then closes the batch and posts its SETTLEMENT"
              + " transaction. Runs synchronously. The batch is the natural idempotency key: a"
              + " batch whose job completed is not run again (alreadyComplete, 200), a failed job"
              + " resumes from its failed step, and a launch while the same batch's job runs is"
              + " rejected with 409 SETTLEMENT_JOB_RUNNING. A settlement date whose cutoff has"
              + " not passed is rejected with 422 INVALID_SETTLEMENT_JOB, so a batch is never"
              + " closed while items can still settle on its date. 201 when an execution ran.")
  @PostMapping(
      path = "/v1/settlement-jobs",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<SettlementJobResponse> launch(
      @Valid @RequestBody SettlementJobRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId ledger = resources.ledger(principal, request.ledgerId());
    JobView job =
        jobs.launchAfterCutoff(
            request.integration(),
            ledger,
            currency(request.currency()),
            request.settlementDate(),
            PrincipalId.of(principal.keyId()));
    if (job.alreadyComplete()) {
      return ResponseEntity.ok(view(job));
    }
    return ResponseEntity.created(URI.create("/v1/settlement-jobs/" + job.executionId()))
        .body(view(job));
  }

  @Operation(
      summary = "Get a settlement job execution",
      description = "Requires scope ledger:admin.")
  @GetMapping(
      path = "/v1/settlement-jobs/{executionId}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  SettlementJobResponse job(
      @PathVariable long executionId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    JobView job = jobs.status(executionId);
    LedgerAccess.require(principal, job.ledgerId(), "settlement job");
    return view(job);
  }

  @Operation(
      summary = "Restart a failed settlement job",
      description =
          "Requires scope ledger:admin. Runs the batch's job again from its failed step. An"
              + " execution still marked running whose process ended is marked failed first. A"
              + " completed execution is rejected with 409 SETTLEMENT_JOB_NOT_RESTARTABLE, and"
              + " one that a process still runs with 409 SETTLEMENT_JOB_RUNNING.")
  @PostMapping(
      path = "/v1/settlement-jobs/{executionId}/restart",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<SettlementJobResponse> restart(
      @PathVariable long executionId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    JobView failed = jobs.status(executionId);
    LedgerAccess.require(principal, failed.ledgerId(), "settlement job");
    JobView job = jobs.restart(executionId);
    return ResponseEntity.created(URI.create("/v1/settlement-jobs/" + job.executionId()))
        .body(view(job));
  }

  private static CalendarResponse view(CalendarView calendar) {
    return new CalendarResponse(
        calendar.calendar().code(),
        calendar.calendar().zone().getId(),
        calendar.holidays().stream()
            .map(h -> new CalendarResponse.Holiday(h.date(), h.name()))
            .toList());
  }

  private static SettlementTermsResponse view(String code, SettlementTerms terms) {
    return new SettlementTermsResponse(
        code,
        terms.currency().value(),
        terms.calendarCode(),
        terms.cutoffLocalTime().format(CUTOFF),
        terms.lagBusinessDays());
  }

  private FeeScheduleResponse view(String code, ProcessorFeeSchedule schedule) {
    return new FeeScheduleResponse(
        code,
        schedule.currency().value(),
        schedule.feeBps(),
        money.format(schedule.feeFixedMinor(), schedule.currency()),
        schedule.refundFeePolicy().name());
  }

  private SettlementBatchResponse view(
      SettlementBatch b, List<SettlementItem> items, String nextItemsCursor) {
    Optional<SettlementBatch.Totals> totals = b.totals();
    return new SettlementBatchResponse(
        b.id(),
        b.ledgerId().value(),
        b.integrationCode(),
        b.processorId(),
        b.currency().value(),
        b.settlementDate(),
        b.status().name(),
        totals.map(t -> money.format(t.grossMinor(), b.currency())).orElse(null),
        totals.map(t -> money.format(t.feeMinor(), b.currency())).orElse(null),
        totals.map(t -> money.format(t.netMinor(), b.currency())).orElse(null),
        totals.map(SettlementBatch.Totals::itemCount).orElse(null),
        b.settlementTransactionId().map(t -> t.value()).orElse(null),
        b.closedBy().map(p -> p.value()).orElse(null),
        b.createdAt(),
        b.closedAt().orElse(null),
        items == null ? null : items.stream().map(i -> view(i, b)).toList(),
        nextItemsCursor);
  }

  private SettlementItemResponse view(SettlementItem i, SettlementBatch b) {
    boolean capture = i.kind() == SettlementItemKind.CAPTURE;
    return new SettlementItemResponse(
        i.id(),
        i.kind().name(),
        capture ? i.sourceId() : null,
        capture ? null : i.sourceId(),
        i.sourceTransactionId(),
        money.format(i.grossMinor(), b.currency()),
        money.format(i.processorFeeMinor(), b.currency()),
        money.format(i.netMinor(), b.currency()),
        i.recordedAt(),
        i.late());
  }

  private static SettlementJobResponse view(JobView job) {
    return new SettlementJobResponse(
        job.executionId(),
        job.instanceId(),
        job.status(),
        job.exitCode(),
        job.exitDescription(),
        job.integrationCode(),
        job.ledgerId().value(),
        job.currency().value(),
        job.settlementDate(),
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

  private static CurrencyCode currency(String code) {
    if (code == null || !code.matches("[A-Z]{3}")) {
      throw ApiException.badRequest("INVALID_PARAMETER", "currency must be an ISO 4217 code");
    }
    return CurrencyCode.of(code);
  }

  private static SettlementBatchStatus status(String status) {
    try {
      return SettlementBatchStatus.valueOf(status);
    } catch (IllegalArgumentException e) {
      throw ApiException.badRequest("INVALID_PARAMETER", "status must be OPEN or CLOSED");
    }
  }

  private static int pageSize(Integer requested, int fallback, int max) {
    int size = requested == null ? fallback : requested;
    if (size < 1 || size > max) {
      throw ApiException.badRequest("INVALID_PARAMETER", "limit must be between 1 and " + max);
    }
    return size;
  }

  private record BatchCursor(LocalDate date, UUID id) {}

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

  private static BatchCursor decodeBatch(String cursor, UUID ledgerId) {
    try {
      String[] p = decode(BATCH_CURSOR, cursor, 3);
      if (!UUID.fromString(p[0]).equals(ledgerId)) {
        throw new IllegalArgumentException();
      }
      return new BatchCursor(LocalDate.parse(p[1]), UUID.fromString(p[2]));
    } catch (RuntimeException e) {
      throw ApiException.badRequest("INVALID_CURSOR", "the cursor is not valid for this listing");
    }
  }

  private static UUID decodeItem(String cursor, UUID batchId) {
    try {
      String[] p = decode(ITEM_CURSOR, cursor, 2);
      if (!UUID.fromString(p[0]).equals(batchId)) {
        throw new IllegalArgumentException();
      }
      return UUID.fromString(p[1]);
    } catch (RuntimeException e) {
      throw ApiException.badRequest("INVALID_CURSOR", "the cursor is not valid for this batch");
    }
  }

  static HttpStatus statusOf(SettlementErrorCode code) {
    return switch (code) {
      case CALENDAR_NOT_FOUND,
          HOLIDAY_NOT_FOUND,
          INTEGRATION_NOT_FOUND,
          SETTLEMENT_TERMS_NOT_FOUND,
          FEE_SCHEDULE_NOT_FOUND,
          PROCESSOR_NOT_FOUND,
          SETTLEMENT_BATCH_NOT_FOUND,
          SETTLEMENT_JOB_NOT_FOUND ->
          HttpStatus.NOT_FOUND;
      case DUPLICATE_CALENDAR, SETTLEMENT_JOB_RUNNING, SETTLEMENT_JOB_NOT_RESTARTABLE ->
          HttpStatus.CONFLICT;
      case INVALID_CALENDAR,
          INVALID_SETTLEMENT_TERMS,
          INVALID_FEE_SCHEDULE,
          INVALID_SETTLEMENT_JOB ->
          HttpStatus.UNPROCESSABLE_CONTENT;
    };
  }
}
