package com.ledgerline.settlement.application;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.settlement.domain.BusinessCalendar;
import com.ledgerline.settlement.domain.ProcessorFeeSchedule;
import com.ledgerline.settlement.domain.SettlementDates;
import com.ledgerline.settlement.domain.SettlementTerms;
import com.ledgerline.settlement.persistence.SettlementBatchRepository.BatchKey;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.time.LocalDate;
import java.util.UUID;

/**
 * Everything one settlement job run needs: the batch it assembles and closes, the processor whose
 * items it settles, and the terms, calendar and fee schedule read when the run started.
 */
public record SettlementRun(
    UUID integrationId,
    String integrationCode,
    LedgerId ledgerId,
    CurrencyCode currency,
    LocalDate settlementDate,
    UUID processorId,
    AccountId receivableAccountId,
    SettlementTerms terms,
    BusinessCalendar calendar,
    ProcessorFeeSchedule feeSchedule,
    PrincipalId principal) {

  /** Items recorded before this instant settle on or before the run's settlement date. */
  public Instant settledBefore() {
    return SettlementDates.settledBefore(settlementDate, terms, calendar);
  }

  BatchKey key() {
    return new BatchKey(integrationId, ledgerId, currency, settlementDate);
  }
}
