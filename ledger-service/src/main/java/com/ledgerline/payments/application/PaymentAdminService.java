package com.ledgerline.payments.application;

import com.ledgerline.ledger.application.PaymentLedger;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountSpec;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payments.domain.Merchant;
import com.ledgerline.payments.domain.MerchantId;
import com.ledgerline.payments.domain.PaymentErrorCode;
import com.ledgerline.payments.domain.PaymentException;
import com.ledgerline.payments.domain.Processor;
import com.ledgerline.payments.domain.ProcessorId;
import com.ledgerline.payments.domain.ProcessorIntegration;
import com.ledgerline.payments.persistence.PaymentPartyRepository;
import com.ledgerline.payments.persistence.PaymentSqlErrors;
import com.ledgerline.shared.money.CurrencyCode;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import java.util.regex.Pattern;
import org.springframework.dao.DataIntegrityViolationException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Merchants, processor integrations and processors. A processor integration is a shared external
 * endpoint; merchants and processors belong to a ledger, and each is created with its own ledger
 * account in the same transaction: a merchant's payable (a credit-normal liability that may go
 * negative, since refunds and chargebacks can exceed what the merchant is owed) and a processor's
 * receivable (a debit-normal asset).
 */
@Service
public class PaymentAdminService {

  private static final Pattern CODE = Pattern.compile("[A-Z0-9][A-Z0-9_-]{0,31}");
  private static final Pattern BASE_URL = Pattern.compile("https?://[^\\s/?#]+(/[^\\s?#]*)?");
  private static final Pattern SECRET_REF = Pattern.compile("[A-Za-z0-9][A-Za-z0-9_.-]{0,63}");

  private final PaymentPartyRepository parties;
  private final PaymentLedger ledger;

  PaymentAdminService(PaymentPartyRepository parties, PaymentLedger ledger) {
    this.parties = parties;
    this.ledger = ledger;
  }

  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Merchant createMerchant(
      PrincipalId principal,
      LedgerId ledgerId,
      String code,
      String name,
      CurrencyCode currency,
      int feeBps,
      long feeFixedMinor) {
    requireCode(code, PaymentErrorCode.INVALID_MERCHANT);
    if (name == null || name.isBlank() || name.length() > 200) {
      throw invalid(PaymentErrorCode.INVALID_MERCHANT, "merchant name must be 1 to 200 characters");
    }
    if (feeBps < 0 || feeBps > 10_000 || feeFixedMinor < 0) {
      throw invalid(
          PaymentErrorCode.INVALID_MERCHANT,
          "fee basis points must be 0 to 10000 and the fixed fee non-negative");
    }
    try {
      Account payable =
          ledger.openAccount(
              ledgerId,
              new AccountSpec(
                  "MERCHANT_PAYABLE_" + code,
                  "Merchant payable " + code,
                  AccountType.LIABILITY,
                  NormalBalance.CREDIT,
                  currency,
                  true));
      return parties.insertMerchant(
          MerchantId.random(),
          ledgerId,
          code,
          name,
          currency,
          payable.id(),
          feeBps,
          feeFixedMinor,
          principal);
    } catch (LedgerException e) {
      throw accountTaken(e, PaymentErrorCode.DUPLICATE_MERCHANT_CODE, code);
    } catch (DataIntegrityViolationException e) {
      throw duplicate(
          e, "merchants_ledger_code_key", PaymentErrorCode.DUPLICATE_MERCHANT_CODE, code);
    }
  }

  @Transactional(isolation = Isolation.READ_COMMITTED)
  public ProcessorIntegration createIntegration(
      PrincipalId principal,
      String code,
      String baseUrl,
      String callbackSecretRef,
      boolean enabled) {
    requireCode(code, PaymentErrorCode.INVALID_PROCESSOR_INTEGRATION);
    if (baseUrl == null || baseUrl.length() > 2048 || !BASE_URL.matcher(baseUrl).matches()) {
      throw invalid(
          PaymentErrorCode.INVALID_PROCESSOR_INTEGRATION,
          "base URL must be an http or https URL with no query or fragment");
    }
    String secretRef = callbackSecretRef == null ? code : callbackSecretRef;
    if (!SECRET_REF.matcher(secretRef).matches()) {
      throw invalid(
          PaymentErrorCode.INVALID_PROCESSOR_INTEGRATION,
          "callback secret reference must be 1 to 64 of letters, digits, '_', '.' or '-'");
    }
    try {
      return parties.insertIntegration(
          UUID.randomUUID(), code, baseUrl, secretRef, enabled, principal);
    } catch (DataIntegrityViolationException e) {
      if (PaymentSqlErrors.uniqueViolation(e)
          .filter("processor_integrations_code_key"::equals)
          .isPresent()) {
        throw new PaymentException(
            PaymentErrorCode.DUPLICATE_PROCESSOR_INTEGRATION,
            "processor integration " + code + " already exists");
      }
      throw e;
    }
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Optional<ProcessorIntegration> integration(String code) {
    return parties.findIntegration(code);
  }

  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Processor createProcessor(
      PrincipalId principal,
      LedgerId ledgerId,
      String integrationCode,
      CurrencyCode currency,
      int priority,
      boolean enabled) {
    ProcessorIntegration integration =
        parties
            .findIntegration(integrationCode)
            .orElseThrow(() ->
                new PaymentException(
                    PaymentErrorCode.PROCESSOR_INTEGRATION_NOT_FOUND,
                    "no processor integration " + integrationCode));
    String code = integration.code();
    if (priority < 0) {
      throw invalid(PaymentErrorCode.INVALID_PROCESSOR, "processor priority must be non-negative");
    }
    try {
      Account receivable =
          ledger.openAccount(
              ledgerId,
              new AccountSpec(
                  "PROCESSOR_RECEIVABLE_" + code,
                  "Processor receivable " + code,
                  AccountType.ASSET,
                  NormalBalance.DEBIT,
                  currency,
                  true));
      return parties.insertProcessor(
          ProcessorId.random(),
          ledgerId,
          integration,
          currency,
          receivable.id(),
          priority,
          enabled,
          principal);
    } catch (LedgerException e) {
      throw accountTaken(e, PaymentErrorCode.DUPLICATE_PROCESSOR_CODE, code);
    } catch (DataIntegrityViolationException e) {
      throw duplicate(
          e, "processors_ledger_code_key", PaymentErrorCode.DUPLICATE_PROCESSOR_CODE, code);
    }
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Optional<Merchant> merchant(MerchantId id) {
    return parties.findMerchant(id);
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Optional<Processor> processor(ProcessorId id) {
    return parties.findProcessor(id);
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public List<Merchant> merchants(LedgerId ledgerId) {
    return parties.merchants(ledgerId);
  }

  /** The processors of every ledger that uses the integration, by ledger and currency. */
  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public List<Processor> processorsOfIntegration(UUID integrationId) {
    return parties.processorsOfIntegration(integrationId);
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public List<Processor> processors(LedgerId ledgerId) {
    return parties.processors(ledgerId);
  }

  private static void requireCode(String code, PaymentErrorCode error) {
    if (code == null || !CODE.matcher(code).matches()) {
      throw invalid(error, "code must be 1 to 32 upper-case letters, digits, '_' or '-'");
    }
  }

  /**
   * The merchant's or processor's account code is derived from its code, so a taken code shows
   * here.
   */
  private static RuntimeException accountTaken(
      LedgerException e, PaymentErrorCode code, String value) {
    if (e.code() == LedgerErrorCode.DUPLICATE_ACCOUNT_CODE) {
      return new PaymentException(
          code, "code " + value + " is already used in this ledger (" + e.getMessage() + ")");
    }
    return e;
  }

  private static RuntimeException duplicate(
      DataIntegrityViolationException e, String constraint, PaymentErrorCode code, String value) {
    if (PaymentSqlErrors.uniqueViolation(e).filter(constraint::equals).isPresent()) {
      return new PaymentException(code, "code " + value + " is already used in this ledger");
    }
    return e;
  }

  private static PaymentException invalid(PaymentErrorCode code, String message) {
    return new PaymentException(code, message);
  }
}
