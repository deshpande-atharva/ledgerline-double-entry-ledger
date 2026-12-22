package com.ledgerline.api;

import com.ledgerline.ledger.domain.AccountingPeriod;
import com.ledgerline.ledger.domain.ClosingBalance;
import com.ledgerline.ledger.domain.FxConversion;
import com.ledgerline.ledger.domain.FxPosition;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.LedgerEntry;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import java.util.List;
import org.springframework.stereotype.Component;
import tools.jackson.databind.json.JsonMapper;

/** Maps ledger objects to API representations. */
@Component
class ApiViews {

  private final MoneyFormat money;
  private final JsonMapper json;

  ApiViews(MoneyFormat money, JsonMapper json) {
    this.money = money;
    this.json = json;
  }

  TransactionResponse transaction(LedgerTransaction t) {
    return new TransactionResponse(
        t.id().value(),
        t.ledgerId().value(),
        t.status(),
        t.kind(),
        t.description(),
        t.externalReference(),
        t.metadataJson() == null ? null : json.readTree(t.metadataJson()),
        t.effectiveAt(),
        t.createdAt(),
        t.bookingSeq(),
        t.createdBy().value(),
        t.reversesTransactionId().map(TransactionId::value).orElse(null),
        t.adjustsTransactionId().map(TransactionId::value).orElse(null),
        t.reason().orElse(null),
        t.entries().stream().map(this::entry).toList());
  }

  HoldResponse hold(Hold h) {
    return new HoldResponse(
        h.id().value(),
        h.ledgerId().value(),
        h.state(),
        h.sourceAccountId().value(),
        h.destinationAccountId().value(),
        money.format(h.authorizedAmount()),
        h.capturedAmount().map(money::format).orElse(null),
        h.authorizationTransactionId().value(),
        h.captureTransactionId().map(TransactionId::value).orElse(null),
        h.expiresAt(),
        h.createdBy().value(),
        h.closedBy().map(PrincipalId::value).orElse(null),
        h.createdAt(),
        h.closedAt().orElse(null));
  }

  FxConversionResponse fxConversion(FxConversion c) {
    return new FxConversionResponse(
        c.id().value(),
        c.ledgerId().value(),
        c.transactionId().value(),
        c.sourceAccountId().value(),
        c.targetAccountId().value(),
        money.format(c.sourceAmount()),
        money.format(c.targetAmount()),
        c.rate().toPlainString(),
        plain(c.unroundedTargetMinor()),
        c.roundingMode(),
        plain(c.residualMinor()),
        c.rateSource(),
        c.quoteReference(),
        c.createdBy().value(),
        c.createdAt());
  }

  FxPositionListResponse fxPositions(List<FxPosition> positions) {
    return new FxPositionListResponse(
        positions.stream()
            .map(p ->
                new FxPositionListResponse.Position(
                    p.account().currency().value(),
                    p.account().id().value(),
                    p.account().code(),
                    p.account().normalBalance(),
                    money.format(p.posted())))
            .toList());
  }

  PeriodResponse period(AccountingPeriod p, List<ClosingBalance> closingBalances) {
    return new PeriodResponse(
        p.id().value(),
        p.ledgerId().value(),
        p.startsAt(),
        p.endsAt(),
        p.status(),
        p.closedAt().orElse(null),
        p.closedBy().map(PrincipalId::value).orElse(null),
        closingBalances == null
            ? null
            : closingBalances.stream()
                .map(b ->
                    new PeriodResponse.ClosingBalanceResponse(
                        b.accountId().value(),
                        money.format(b.postedDebits(), b.currency()),
                        money.format(b.postedCredits(), b.currency())))
                .toList());
  }

  EntryResponse entry(LedgerEntry e) {
    return new EntryResponse(
        e.transactionId().value(),
        e.accountId().value(),
        e.direction(),
        money.format(e.amount()),
        e.status(),
        e.accountVersion(),
        e.effectiveAt());
  }

  private static String plain(java.math.BigDecimal value) {
    return value.signum() == 0 ? "0" : value.stripTrailingZeros().toPlainString();
  }
}
