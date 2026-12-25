package com.ledgerline.settlement.application;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.payments.application.PaymentAdminService;
import com.ledgerline.payments.domain.Processor;
import com.ledgerline.payments.domain.ProcessorIntegration;
import com.ledgerline.settlement.domain.BusinessCalendar;
import com.ledgerline.settlement.domain.ProcessorFeeSchedule;
import com.ledgerline.settlement.domain.SettlementErrorCode;
import com.ledgerline.settlement.domain.SettlementException;
import com.ledgerline.settlement.domain.SettlementTerms;
import com.ledgerline.settlement.persistence.SettlementReferenceRepository;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.LocalDate;
import org.springframework.stereotype.Component;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/** Resolves the parameters of a settlement job into a {@link SettlementRun}. */
@Component
public class SettlementRunResolver {

  private final PaymentAdminService payments;
  private final SettlementReferenceRepository references;

  SettlementRunResolver(PaymentAdminService payments, SettlementReferenceRepository references) {
    this.payments = payments;
    this.references = references;
  }

  /**
   * @throws SettlementException when the integration, its processor in the ledger and currency, its
   *     settlement terms, calendar or fee schedule do not exist
   */
  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public SettlementRun resolve(
      String integrationCode,
      LedgerId ledgerId,
      CurrencyCode currency,
      LocalDate settlementDate,
      PrincipalId principal) {
    ProcessorIntegration integration =
        payments
            .integration(integrationCode)
            .orElseThrow(() ->
                new SettlementException(
                    SettlementErrorCode.INTEGRATION_NOT_FOUND,
                    "processor integration " + integrationCode + " does not exist"));
    Processor processor =
        payments.processors(ledgerId).stream()
            .filter(p -> p.integrationId().equals(integration.id()))
            .filter(p -> p.currency().equals(currency))
            .findFirst()
            .orElseThrow(() ->
                new SettlementException(
                    SettlementErrorCode.PROCESSOR_NOT_FOUND,
                    "ledger %s has no %s processor of integration %s"
                        .formatted(ledgerId, currency, integrationCode)));
    SettlementTerms terms =
        references
            .terms(integration.id(), currency)
            .orElseThrow(() ->
                new SettlementException(
                    SettlementErrorCode.SETTLEMENT_TERMS_NOT_FOUND,
                    "integration %s has no settlement terms for %s"
                        .formatted(integrationCode, currency)));
    BusinessCalendar calendar =
        references
            .calendar(terms.calendarCode())
            .orElseThrow(() ->
                new SettlementException(
                    SettlementErrorCode.CALENDAR_NOT_FOUND,
                    "calendar " + terms.calendarCode() + " does not exist"));
    ProcessorFeeSchedule fees =
        references
            .feeSchedule(integration.id(), currency)
            .orElseThrow(() ->
                new SettlementException(
                    SettlementErrorCode.FEE_SCHEDULE_NOT_FOUND,
                    "integration %s has no fee schedule for %s"
                        .formatted(integrationCode, currency)));
    return new SettlementRun(
        integration.id(),
        integration.code(),
        ledgerId,
        currency,
        settlementDate,
        processor.id().value(),
        processor.receivableAccountId(),
        terms,
        calendar,
        fees,
        principal);
  }
}
