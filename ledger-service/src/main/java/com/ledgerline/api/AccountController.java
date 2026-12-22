package com.ledgerline.api;

import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.BalanceSnapshot;
import com.ledgerline.ledger.domain.EntryPage;
import com.ledgerline.ledger.domain.PostedBalance;
import com.ledgerline.security.ApiKeyPrincipal;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.Parameter;
import io.swagger.v3.oas.annotations.tags.Tag;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.Base64;
import java.util.UUID;
import org.springframework.http.MediaType;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.RequestParam;
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "Accounts")
class AccountController {

  private static final int DEFAULT_PAGE_SIZE = 100;
  private static final String CURSOR_PREFIX = "e1:";

  private final ResourceLookup resources;
  private final BalanceService balances;
  private final LedgerQueryService queries;
  private final MoneyFormat money;
  private final ApiViews views;

  AccountController(
      ResourceLookup resources,
      BalanceService balances,
      LedgerQueryService queries,
      MoneyFormat money,
      ApiViews views) {
    this.resources = resources;
    this.balances = balances;
    this.queries = queries;
    this.money = money;
    this.views = views;
  }

  @Operation(summary = "Get an account", description = "Requires scope ledger:read.")
  @GetMapping(path = "/v1/accounts/{accountId}", produces = MediaType.APPLICATION_JSON_VALUE)
  AccountResponse account(
      @PathVariable UUID accountId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    return AccountResponse.of(resources.account(principal, accountId));
  }

  @Operation(
      summary = "Get an account's balance",
      description =
          "Without parameters: current posted, pending and available balances. With asOfVersion"
              + " or asOfEffective (not both): the posted balance at that point. Requires scope"
              + " ledger:read.")
  @GetMapping(
      path = "/v1/accounts/{accountId}/balance",
      produces = MediaType.APPLICATION_JSON_VALUE)
  BalanceResponse balance(
      @PathVariable UUID accountId,
      @Parameter(description = "Posted balance after this account version was applied")
          @RequestParam(required = false)
          Long asOfVersion,
      @Parameter(
              description = "Posted balance counting entries effective at or before this instant")
          @RequestParam(required = false)
          Instant asOfEffective,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    if (asOfVersion != null && asOfEffective != null) {
      throw ApiException.badRequest(
          "CONFLICTING_PARAMETERS", "asOfVersion and asOfEffective are mutually exclusive");
    }
    if (asOfVersion != null && asOfVersion < 0) {
      throw ApiException.badRequest("INVALID_PARAMETER", "asOfVersion must not be negative");
    }
    Account account = resources.account(principal, accountId);
    String currency = account.currency().value();
    if (asOfVersion != null) {
      PostedBalance posted = balances.asOfVersion(account.id(), asOfVersion);
      return new BalanceResponse(
          accountId, currency, money.format(posted.posted()), null, null, null, asOfVersion, null);
    }
    if (asOfEffective != null) {
      PostedBalance posted = balances.asOfEffective(account.id(), asOfEffective);
      return new BalanceResponse(
          accountId,
          currency,
          money.format(posted.posted()),
          null,
          null,
          null,
          null,
          asOfEffective);
    }
    BalanceSnapshot current = balances.current(account.id());
    return new BalanceResponse(
        accountId,
        currency,
        money.format(current.posted()),
        money.format(current.pending()),
        money.format(current.available()),
        current.version(),
        null,
        null);
  }

  @Operation(
      summary = "List an account's entries in account-version order",
      description =
          "Keyset pagination: pass nextCursor from the previous page as cursor. Requires scope"
              + " ledger:read.")
  @GetMapping(
      path = "/v1/accounts/{accountId}/entries",
      produces = MediaType.APPLICATION_JSON_VALUE)
  EntryPageResponse entries(
      @PathVariable UUID accountId,
      @Parameter(description = "Page size, 1 to 500") @RequestParam(required = false) Integer limit,
      @Parameter(description = "Opaque cursor from a previous page") @RequestParam(required = false)
          String cursor,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    int size = limit == null ? DEFAULT_PAGE_SIZE : limit;
    if (size < 1 || size > LedgerQueryService.MAX_PAGE_SIZE) {
      throw ApiException.badRequest(
          "INVALID_PARAMETER", "limit must be between 1 and " + LedgerQueryService.MAX_PAGE_SIZE);
    }
    Account account = resources.account(principal, accountId);
    long afterVersion = cursor == null ? 0 : decodeCursor(cursor, accountId);
    EntryPage page = queries.entries(account.id(), afterVersion, size);
    return new EntryPageResponse(
        page.entries().stream().map(views::entry).toList(),
        page.nextAfterVersion().isPresent()
            ? encodeCursor(accountId, page.nextAfterVersion().getAsLong())
            : null);
  }

  static String encodeCursor(UUID accountId, long afterVersion) {
    return Base64.getUrlEncoder()
        .withoutPadding()
        .encodeToString(
            (CURSOR_PREFIX + accountId + ":" + afterVersion).getBytes(StandardCharsets.US_ASCII));
  }

  static long decodeCursor(String cursor, UUID accountId) {
    try {
      String decoded = new String(Base64.getUrlDecoder().decode(cursor), StandardCharsets.US_ASCII);
      String expectedPrefix = CURSOR_PREFIX + accountId + ":";
      if (!decoded.startsWith(expectedPrefix)) {
        throw new IllegalArgumentException("cursor belongs to a different account");
      }
      long version = Long.parseLong(decoded.substring(expectedPrefix.length()));
      if (version < 0) {
        throw new IllegalArgumentException("negative version");
      }
      return version;
    } catch (IllegalArgumentException e) {
      throw ApiException.badRequest("INVALID_CURSOR", "The cursor is not valid for this account");
    }
  }
}
