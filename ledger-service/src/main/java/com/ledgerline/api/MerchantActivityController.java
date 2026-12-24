package com.ledgerline.api;

import com.ledgerline.activity.ActivityCursor;
import com.ledgerline.activity.ActivityItem;
import com.ledgerline.activity.ActivityPage;
import com.ledgerline.activity.MerchantActivityService;
import com.ledgerline.activity.ProjectionException;
import com.ledgerline.activity.ProjectionHealth;
import com.ledgerline.activity.ProjectionStatus;
import com.ledgerline.payments.application.PaymentAdminService;
import com.ledgerline.payments.domain.Merchant;
import com.ledgerline.payments.domain.MerchantId;
import com.ledgerline.security.ApiKeyPrincipal;
import com.ledgerline.shared.money.CurrencyCode;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.tags.Tag;
import java.net.URI;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.Base64;
import java.util.Optional;
import java.util.UUID;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "Merchant activity")
class MerchantActivityController {

  static final String PROJECTION_PATH = "/v1/admin/projections/merchant-activity";
  private static final int DEFAULT_PAGE_SIZE = 50;
  private static final String CURSOR_PREFIX = "ma1:";

  private final MerchantActivityService activity;
  private final PaymentAdminService admin;
  private final MoneyFormat money;

  MerchantActivityController(
      MerchantActivityService activity, PaymentAdminService admin, MoneyFormat money) {
    this.activity = activity;
    this.admin = admin;
    this.money = money;
  }

  @Operation(
      summary = "List a merchant's payment activity",
      description =
          "Read from the merchant activity projection, which is built from payment events and is"
              + " eventually consistent: lagEvents counts payment events published but not yet"
              + " applied. Items are ordered by occurrence time, then payment and payment version."
              + " Keyset pagination: pass nextCursor as cursor. Requires scope ledger:read.")
  @GetMapping(
      path = "/v1/merchants/{merchantId}/activity",
      produces = MediaType.APPLICATION_JSON_VALUE)
  MerchantActivityResponse merchantActivity(
      @PathVariable UUID merchantId,
      @Parameter(description = "Page size, 1 to 200") @RequestParam(required = false) Integer limit,
      @Parameter(description = "Opaque cursor from a previous page") @RequestParam(required = false)
          String cursor,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    Merchant merchant =
        admin
            .merchant(MerchantId.of(merchantId))
            .orElseThrow(() -> ApiException.notFound("merchant"));
    LedgerAccess.require(principal, merchant.ledgerId(), "merchant");
    int size = limit == null ? DEFAULT_PAGE_SIZE : limit;
    if (size < 1 || size > MerchantActivityService.MAX_PAGE) {
      throw ApiException.badRequest(
          "INVALID_PARAMETER", "limit must be between 1 and " + MerchantActivityService.MAX_PAGE);
    }
    Optional<ActivityCursor> after =
        cursor == null ? Optional.empty() : Optional.of(decodeCursor(cursor, merchantId));
    ActivityPage page = activity.page(merchantId, after, size);
    return new MerchantActivityResponse(
        merchantId,
        page.projectionVersion(),
        page.lagEvents(),
        page.items().stream().map(this::item).toList(),
        page.next().map(c -> encodeCursor(merchantId, c)).orElse(null));
  }

  @Operation(
      summary = "Show the merchant activity projection's versions and lag",
      description = "Requires scope ledger:admin and a key not restricted to a ledger.")
  @GetMapping(path = PROJECTION_PATH, produces = MediaType.APPLICATION_JSON_VALUE)
  ProjectionStatusResponse projection(@AuthenticationPrincipal ApiKeyPrincipal principal) {
    AdminAccess.requireUnrestricted(principal);
    ProjectionStatus s = activity.status();
    return new ProjectionStatusResponse(
        s.projection(),
        s.activeVersion(),
        s.buildingVersion().orElse(null),
        s.lagEvents(),
        s.parkedEvents(),
        s.consumersEnabled());
  }

  @Operation(
      summary = "Rebuild the merchant activity projection",
      description =
          "Builds a new projection version by consuming the payments topic from its earliest"
              + " offset under a new consumer group. Reads switch to the new version in one"
              + " transaction once it has reached the active version's position; the previous"
              + " version is deleted after the switch. One rebuild runs at a time. Requires scope"
              + " ledger:admin and a key not restricted to a ledger.")
  @PostMapping(path = PROJECTION_PATH + "/rebuilds", produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<ProjectionRebuildResponse> rebuild(
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    AdminAccess.requireUnrestricted(principal);
    UUID id;
    try {
      id = activity.startRebuild(principal.keyId());
    } catch (ProjectionException e) {
      throw new ApiException(HttpStatus.CONFLICT, e.code(), e.getMessage());
    }
    return ResponseEntity.accepted()
        .location(URI.create(PROJECTION_PATH + "/rebuilds/" + id))
        .body(rebuildView(activity.rebuild(id).orElseThrow()));
  }

  @Operation(
      summary = "Show a rebuild of the merchant activity projection",
      description = "Requires scope ledger:admin and a key not restricted to a ledger.")
  @GetMapping(
      path = PROJECTION_PATH + "/rebuilds/{rebuildId}",
      produces = MediaType.APPLICATION_JSON_VALUE)
  ProjectionRebuildResponse rebuildStatus(
      @PathVariable UUID rebuildId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    AdminAccess.requireUnrestricted(principal);
    return rebuildView(
        activity.rebuild(rebuildId).orElseThrow(() -> ApiException.notFound("rebuild")));
  }

  @Operation(
      summary = "Compare the merchant activity projection with the recorded payments",
      description =
          "Compares the latest projected event of each payment with the payment in PostgreSQL,"
              + " from one snapshot. Payments with published events not yet applied are counted"
              + " as lagging, not as mismatches. This is a read-model health report, separate from"
              + " the ledger verifier. Requires scope ledger:admin and a key not restricted to a"
              + " ledger.")
  @GetMapping(path = PROJECTION_PATH + "/health", produces = MediaType.APPLICATION_JSON_VALUE)
  ProjectionHealthResponse health(
      @Parameter(description = "Limit the comparison to one merchant")
          @RequestParam(required = false)
          UUID merchantId,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    AdminAccess.requireUnrestricted(principal);
    ProjectionHealth h = activity.health(Optional.ofNullable(merchantId));
    return new ProjectionHealthResponse(
        "merchant-activity",
        h.checkedAt(),
        h.projectionVersion(),
        h.healthy(),
        h.payments(),
        h.consistent(),
        h.lagging(),
        h.unpublished(),
        h.mismatches().stream()
            .map(m ->
                new ProjectionHealthResponse.Mismatch(
                    m.paymentId(), m.field(), m.expected(), m.actual()))
            .toList());
  }

  private MerchantActivityResponse.Item item(ActivityItem i) {
    CurrencyCode currency = CurrencyCode.of(i.currency());
    return new MerchantActivityResponse.Item(
        i.eventId(),
        i.paymentId(),
        i.aggregateVersion(),
        i.eventType(),
        i.refundId().orElse(null),
        i.refundStatus().orElse(null),
        i.refundAmountMinor().map(a -> money.format(a, currency)).orElse(null),
        i.fromStatus().orElse(null),
        i.status(),
        i.cause(),
        i.method(),
        money.format(i.amountMinor(), currency),
        i.capturedAmountMinor().map(a -> money.format(a, currency)).orElse(null),
        i.feeMinor().map(a -> money.format(a, currency)).orElse(null),
        money.format(i.refundedMinor(), currency),
        i.occurredAt());
  }

  private static ProjectionRebuildResponse rebuildView(MerchantActivityService.Rebuild r) {
    return new ProjectionRebuildResponse(
        r.id(),
        "merchant-activity",
        r.projectionVersion(),
        r.status(),
        r.startedAt(),
        r.finishedAt().orElse(null));
  }

  static String encodeCursor(UUID merchantId, ActivityCursor c) {
    String raw =
        CURSOR_PREFIX
            + merchantId
            + ":"
            + c.occurredAt()
            + ":"
            + c.paymentId()
            + ":"
            + c.aggregateVersion();
    return Base64.getUrlEncoder()
        .withoutPadding()
        .encodeToString(raw.getBytes(StandardCharsets.US_ASCII));
  }

  static ActivityCursor decodeCursor(String cursor, UUID merchantId) {
    try {
      String decoded = new String(Base64.getUrlDecoder().decode(cursor), StandardCharsets.US_ASCII);
      String prefix = CURSOR_PREFIX + merchantId + ":";
      if (!decoded.startsWith(prefix)) {
        throw new IllegalArgumentException("cursor belongs to a different merchant");
      }
      String rest = decoded.substring(prefix.length());
      int last = rest.lastIndexOf(':');
      int middle = rest.lastIndexOf(':', last - 1);
      return new ActivityCursor(
          Instant.parse(rest.substring(0, middle)),
          UUID.fromString(rest.substring(middle + 1, last)),
          Long.parseLong(rest.substring(last + 1)));
    } catch (RuntimeException e) {
      throw ApiException.badRequest("INVALID_CURSOR", "The cursor is not valid for this merchant");
    }
  }
}
