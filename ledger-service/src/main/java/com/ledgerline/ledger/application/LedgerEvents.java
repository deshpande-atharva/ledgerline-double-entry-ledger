package com.ledgerline.ledger.application;

import com.ledgerline.events.v1.AccountingPeriodClosed;
import com.ledgerline.events.v1.FxConversionExecuted;
import com.ledgerline.events.v1.LedgerTransactionPosted;
import com.ledgerline.events.v1.PeriodClosingBalance;
import com.ledgerline.events.v1.PostedEntry;
import com.ledgerline.ledger.domain.AccountingPeriod;
import com.ledgerline.ledger.domain.ClosingBalance;
import com.ledgerline.ledger.domain.FxConversion;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingPlan;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.outbox.AggregateType;
import com.ledgerline.outbox.OutboxWriter;
import java.math.BigDecimal;
import java.time.Instant;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import org.springframework.stereotype.Component;

/** Writes the ledger's events to the outbox, inside the transaction that records each fact. */
@Component
class LedgerEvents {

  private final OutboxWriter outbox;

  LedgerEvents(OutboxWriter outbox) {
    this.outbox = outbox;
  }

  void transactionPosted(
      TransactionId transactionId,
      PostingCommand command,
      Instant effectiveAt,
      long bookingSeq,
      PrincipalId principal,
      TransactionId reverses,
      List<PostingPlan.PlannedEntry> planned,
      List<UUID> entryIds) {
    List<PostedEntry> entries = new ArrayList<>(planned.size());
    for (int i = 0; i < planned.size(); i++) {
      PostingPlan.PlannedEntry e = planned.get(i);
      entries.add(
          PostedEntry.newBuilder()
              .setEntryId(entryIds.get(i).toString())
              .setAccountId(e.line().accountId().value().toString())
              .setAccountVersion(e.accountVersion())
              .setDirection(e.line().direction().name())
              .setAmountMinor(e.line().amount().amountMinor())
              .setCurrency(e.line().amount().currency().value())
              .build());
    }
    UUID id = transactionId.value();
    outbox.append(
        AggregateType.LEDGER_TRANSACTION,
        LedgerTransactionPosted.class,
        id,
        id,
        command.ledgerId().value(),
        effectiveAt,
        envelope ->
            LedgerTransactionPosted.newBuilder()
                .setEnvelope(envelope)
                .setTransactionId(id.toString())
                .setLedgerId(command.ledgerId().value().toString())
                .setKind(command.kind().name())
                .setEffectiveAt(effectiveAt)
                .setBookingSeq(bookingSeq)
                .setDescription(command.description())
                .setExternalReference(command.externalReference())
                .setReversesTransactionId(text(reverses))
                .setAdjustsTransactionId(text(command.adjustsTransactionId()))
                .setReason(command.reason())
                .setCreatedBy(principal.value().toString())
                .setEntries(entries)
                .build());
  }

  void fxConverted(FxConversion c, Instant effectiveAt) {
    UUID id = c.id().value();
    outbox.append(
        AggregateType.FX_CONVERSION,
        FxConversionExecuted.class,
        id,
        id,
        c.ledgerId().value(),
        effectiveAt,
        envelope ->
            FxConversionExecuted.newBuilder()
                .setEnvelope(envelope)
                .setConversionId(id.toString())
                .setLedgerId(c.ledgerId().value().toString())
                .setTransactionId(c.transactionId().value().toString())
                .setSourceAccountId(c.sourceAccountId().value().toString())
                .setTargetAccountId(c.targetAccountId().value().toString())
                .setSourceCurrency(c.sourceAmount().currency().value())
                .setTargetCurrency(c.targetAmount().currency().value())
                .setSourceAmountMinor(c.sourceAmount().amountMinor())
                .setTargetAmountMinor(c.targetAmount().amountMinor())
                .setRate(c.rate().toPlainString())
                .setUnroundedTargetMinor(plain(c.unroundedTargetMinor()))
                .setRoundingMode(c.roundingMode())
                .setResidualMinor(plain(c.residualMinor()))
                .setRateSource(c.rateSource())
                .setQuoteReference(c.quoteReference())
                .setEffectiveAt(effectiveAt)
                .setCreatedBy(c.createdBy().value().toString())
                .build());
  }

  void periodClosed(AccountingPeriod period, List<ClosingBalance> balances) {
    UUID id = period.id().value();
    Instant closedAt = period.closedAt().orElseThrow();
    List<PeriodClosingBalance> closing =
        balances.stream()
            .map(b ->
                PeriodClosingBalance.newBuilder()
                    .setAccountId(b.accountId().value().toString())
                    .setCurrency(b.currency().value())
                    .setPostedDebitsMinor(b.postedDebits())
                    .setPostedCreditsMinor(b.postedCredits())
                    .build())
            .toList();
    outbox.append(
        AggregateType.ACCOUNTING_PERIOD,
        AccountingPeriodClosed.class,
        id,
        id,
        period.ledgerId().value(),
        closedAt,
        envelope ->
            AccountingPeriodClosed.newBuilder()
                .setEnvelope(envelope)
                .setPeriodId(id.toString())
                .setLedgerId(period.ledgerId().value().toString())
                .setStartsAt(period.startsAt())
                .setEndsAt(period.endsAt())
                .setClosedAt(closedAt)
                .setClosedBy(period.closedBy().orElseThrow().value().toString())
                .setClosingBalances(closing)
                .build());
  }

  private static String text(TransactionId id) {
    return id == null ? null : id.value().toString();
  }

  private static String plain(BigDecimal value) {
    return value.signum() == 0 ? "0" : value.stripTrailingZeros().toPlainString();
  }
}
