package com.ledgerline.api;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payments.application.PaymentAdminService;
import com.ledgerline.payments.domain.Merchant;
import com.ledgerline.payments.domain.MerchantId;
import com.ledgerline.payments.domain.PaymentErrorCode;
import com.ledgerline.payments.domain.PaymentException;
import com.ledgerline.payments.domain.Processor;
import com.ledgerline.payments.domain.ProcessorId;
import com.ledgerline.security.ApiKeyPrincipal;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.tags.Tag;
import jakarta.validation.Valid;
import java.net.URI;
import java.util.UUID;
import org.springframework.http.MediaType;
import org.springframework.http.ResponseEntity;
import org.springframework.security.core.annotation.AuthenticationPrincipal;
import org.springframework.web.bind.annotation.GetMapping;
import org.springframework.web.bind.annotation.PathVariable;
import org.springframework.web.bind.annotation.PostMapping;
import org.springframework.web.bind.annotation.RequestBody;
import org.springframework.web.bind.annotation.RestController;

@RestController
@Tag(name = "Merchants and processors")
class PaymentAdminController {

  private final PaymentAdminService admin;
  private final ResourceLookup resources;
  private final MoneyFormat money;
  private final PaymentViews views;

  PaymentAdminController(
      PaymentAdminService admin, ResourceLookup resources, MoneyFormat money, PaymentViews views) {
    this.admin = admin;
    this.resources = resources;
    this.money = money;
    this.views = views;
  }

  @Operation(
      summary = "Create a merchant",
      description =
          "Requires scope ledger:admin. Opens the merchant's payable account (MERCHANT_PAYABLE_"
              + "<code>, a credit-normal liability that may go negative) in the same transaction."
              + " A code already used in the ledger is rejected with 409 DUPLICATE_MERCHANT_CODE.")
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/merchants",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<MerchantResponse> createMerchant(
      @PathVariable UUID ledgerId,
      @Valid @RequestBody CreateMerchantRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId ledger = resources.ledger(principal, ledgerId);
    CurrencyCode currency = CurrencyCode.of(request.currency());
    Money feeFixed = money.parse(request.feeFixed());
    if (!feeFixed.currency().equals(currency)) {
      throw new PaymentException(
          PaymentErrorCode.INVALID_MERCHANT, "the fixed fee must be in the merchant's currency");
    }
    Merchant merchant =
        admin.createMerchant(
            PrincipalId.of(principal.keyId()),
            ledger,
            request.code(),
            request.name(),
            currency,
            request.feeBps(),
            feeFixed.amountMinor());
    return ResponseEntity.created(URI.create("/v1/merchants/" + merchant.id()))
        .body(views.merchant(merchant));
  }

  @Operation(summary = "Get a merchant", description = "Requires scope ledger:read.")
  @GetMapping(path = "/v1/merchants/{merchantId}", produces = MediaType.APPLICATION_JSON_VALUE)
  MerchantResponse merchant(
      @PathVariable UUID merchantId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    Merchant merchant =
        admin
            .merchant(MerchantId.of(merchantId))
            .orElseThrow(() -> ApiException.notFound("merchant"));
    LedgerAccess.require(principal, merchant.ledgerId(), "merchant");
    return views.merchant(merchant);
  }

  @Operation(
      summary = "Register a processor",
      description =
          "Requires scope ledger:admin. Opens the processor's receivable account"
              + " (PROCESSOR_RECEIVABLE_<code>, a debit-normal asset) in the same transaction."
              + " Processors are immutable; new payments in the processor's currency are routed to"
              + " enabled processors by ascending priority, skipping those whose circuit is open.")
  @PostMapping(
      path = "/v1/ledgers/{ledgerId}/processors",
      consumes = MediaType.APPLICATION_JSON_VALUE,
      produces = MediaType.APPLICATION_JSON_VALUE)
  ResponseEntity<ProcessorResponse> createProcessor(
      @PathVariable UUID ledgerId,
      @Valid @RequestBody CreateProcessorRequest request,
      @AuthenticationPrincipal ApiKeyPrincipal principal) {
    LedgerId ledger = resources.ledger(principal, ledgerId);
    Processor processor =
        admin.createProcessor(
            PrincipalId.of(principal.keyId()),
            ledger,
            request.code(),
            request.baseUrl(),
            CurrencyCode.of(request.currency()),
            request.priority(),
            request.enabled());
    return ResponseEntity.created(URI.create("/v1/processors/" + processor.id()))
        .body(views.processor(processor));
  }

  @Operation(summary = "Get a processor", description = "Requires scope ledger:read.")
  @GetMapping(path = "/v1/processors/{processorId}", produces = MediaType.APPLICATION_JSON_VALUE)
  ProcessorResponse processor(
      @PathVariable UUID processorId, @AuthenticationPrincipal ApiKeyPrincipal principal) {
    Processor processor =
        admin
            .processor(ProcessorId.of(processorId))
            .orElseThrow(() -> ApiException.notFound("processor"));
    LedgerAccess.require(principal, processor.ledgerId(), "processor");
    return views.processor(processor);
  }
}
