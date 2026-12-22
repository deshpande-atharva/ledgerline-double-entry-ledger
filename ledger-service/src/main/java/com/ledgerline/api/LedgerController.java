package com.ledgerline.api;

import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountSpec;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.security.ApiKeyPrincipal;
import com.ledgerline.shared.money.CurrencyCode;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.media.Content;
import io.swagger.v3.oas.annotations.media.Schema;
import io.swagger.v3.oas.annotations.responses.ApiResponse;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import java.net.URI;
import java.util.Comparator;
import java.util.Map;
import java.util.UUID;
import org.springframework.http.HttpStatus;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "Ledgers")
class LedgerController {

  private final LedgerSetupService setup;
  private final LedgerQueryService queries;
  private final BalanceService balances;
  private final MoneyFormat money;
  private final ResourceLookup resources;

  LedgerController(
      LedgerSetupService setup,
      LedgerQueryService queries,
      BalanceService balances,
      MoneyFormat money,
      ResourceLookup resources) {
    this.setup = setup;
    this.resources = resources;
    this.queries = queries;
    this.balances = balances;
    this.money = money;
  }

  @Operation(
      summary = "Create a ledger with the payments chart of accounts",
      description =
          "Requires scope ledger:admin. Keys restricted to a ledger cannot create ledgers.")
  @ApiResponse(
      responseCode = "201",
      description = "Ledger created with its chart of accounts",
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = LedgerResponse.class)))
  @PostMapping(
      path = "/v1/ledgers",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<LedgerResponse> create(
      @Valid @RequestBody CreateLedgerRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    if (principal.ledgerId().isPresent()) {
      throw new ApiException(
          HttpStatus.FORBIDDEN,
          "LEDGER_RESTRICTED_KEY",
          "A key restricted to one ledger cannot create ledgers");
    }
    LedgerChart chart = setup.createLedger(request.name(), CurrencyCode.of(request.currency()));
    LedgerResponse body =
        new LedgerResponse(
            chart.ledger().id().value(),
            chart.ledger().name(),
            chart.ledger().defaultCurrency().value(),
            chart.accountsByCode().values().stream()
                .sorted(Comparator.comparing(a -> a.code()))
                .map(AccountResponse::of)
                .toList());
    return ResponseEntity.created(URI.create("/v1/ledgers/" + body.id() + "/accounts")).body(body);
  }

  @Operation(
      summary = "Open an account in a ledger",
      description =
          "Requires scope ledger:admin. The account code is unique per ledger: a second account"
              + " with the same code is rejected with 409 DUPLICATE_ACCOUNT_CODE. Accounts are"
              + " immutable once created.")
  @ApiResponse(
      responseCode = "201",
      description = "Account created with a zero balance",
      content =
          @Content(
              mediaType = MediaType.APPLICATION_JSON_VALUE,
              schema = @Schema(implementation = AccountResponse.class)))
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/accounts",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<AccountResponse> createAccount(
      @PathVariable UUID ledgerId,
      @Valid @RequestBody CreateAccountRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId id = resources.ledger(principal, ledgerId);
    Account account =
        setup.openAccount(
            id,
            new AccountSpec(
                request.code(),
                request.name(),
                request.type(),
                request.normalBalance(),
                CurrencyCode.of(request.currency()),
                request.allowNegative(),
                request.systemRole()));
    return ResponseEntity.created(URI.create("/v1/accounts/" + account.id()))
        .body(AccountResponse.of(account));
  }

  @Operation(summary = "List a ledger's accounts", description = "Requires scope ledger:read.")
  @GetMapping(path = "/v1/ledgers/{ledgerId}/accounts", produces = MediaType.APPLICATION_JSON_VALUE)
  AccountListResponse accounts(
      @PathVariable UUID ledgerId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId id = resources.ledger(principal, ledgerId);
    return new AccountListResponse(queries.accounts(id).stream().map(AccountResponse::of).toList());
  }

  @Operation(
      summary = "Trial balance: posted debits minus credits per currency",
      description =
          "Every currency nets to zero in a consistent ledger. Requires scope ledger:read.")
  @GetMapping(
      path = "/v1/ledgers/{ledgerId}/trial-balance",
      produces = MediaType.APPLICATION_JSON_VALUE)
  TrialBalanceResponse trialBalance(
      @PathVariable UUID ledgerId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId id = resources.ledger(principal, ledgerId);
    Map<CurrencyCode, Long> net = balances.trialBalance(id);
    return new TrialBalanceResponse(
        ledgerId,
        net.values().stream().allMatch(v -> v == 0),
        net.entrySet().stream()
            .map(e ->
                new TrialBalanceResponse.CurrencyNet(
                    e.getKey().value(), money.format(e.getValue(), e.getKey())))
            .toList());
  }
}
