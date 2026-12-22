package com.ledgerline.api;

import com.ledgerline.ledger.application.FxConversionService;
import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.application.PeriodService;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountingPeriod;
import com.ledgerline.ledger.domain.FxConversion;
import com.ledgerline.ledger.domain.FxConversionId;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.HoldId;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.PeriodId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.security.ApiKeyPrincipal;
import java.util.UUID;
import org.springframework.stereotype.Component;

/** Loads path resources and applies the caller's ledger scope; anything out of scope is 404. */
@Component
class ResourceLookup {

  private final LedgerQueryService queries;
  private final HoldService holds;
  private final PeriodService periods;
  private final FxConversionService fxConversions;

  ResourceLookup(
      LedgerQueryService queries,
      HoldService holds,
      PeriodService periods,
      FxConversionService fxConversions) {
    this.fxConversions = fxConversions;
    this.queries = queries;
    this.holds = holds;
    this.periods = periods;
  }

  LedgerId ledger(ApiKeyPrincipal principal, UUID ledgerId) {
    LedgerId id = LedgerId.of(ledgerId);
    LedgerAccess.require(principal, id, "ledger");
    if (queries.ledger(id).isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.LEDGER_NOT_FOUND, "ledger " + id + " does not exist");
    }
    return id;
  }

  Account account(ApiKeyPrincipal principal, UUID accountId) {
    Account account =
        queries
            .account(AccountId.of(accountId))
            .orElseThrow(() -> ApiException.notFound("account"));
    LedgerAccess.require(principal, account.ledgerId(), "account");
    return account;
  }

  LedgerTransaction transaction(ApiKeyPrincipal principal, UUID transactionId) {
    LedgerTransaction transaction =
        queries
            .transaction(TransactionId.of(transactionId))
            .orElseThrow(() -> ApiException.notFound("transaction"));
    LedgerAccess.require(principal, transaction.ledgerId(), "transaction");
    return transaction;
  }

  Hold hold(ApiKeyPrincipal principal, UUID holdId) {
    Hold hold = holds.hold(HoldId.of(holdId)).orElseThrow(() -> ApiException.notFound("hold"));
    LedgerAccess.require(principal, hold.ledgerId(), "hold");
    return hold;
  }

  FxConversion fxConversion(ApiKeyPrincipal principal, UUID conversionId) {
    FxConversion conversion =
        fxConversions
            .find(FxConversionId.of(conversionId))
            .orElseThrow(() -> ApiException.notFound("FX conversion"));
    LedgerAccess.require(principal, conversion.ledgerId(), "FX conversion");
    return conversion;
  }

  AccountingPeriod period(ApiKeyPrincipal principal, UUID periodId) {
    AccountingPeriod period =
        periods.find(PeriodId.of(periodId)).orElseThrow(() -> ApiException.notFound("period"));
    LedgerAccess.require(principal, period.ledgerId(), "period");
    return period;
  }
}
