package com.ledgerline.reconciliation.application;

import com.ledgerline.reconciliation.domain.BreakKind;
import com.ledgerline.reconciliation.domain.ExpectedItem;
import com.ledgerline.reconciliation.domain.FileKind;
import com.ledgerline.reconciliation.domain.ParsedFile.ReportLine;
import com.ledgerline.reconciliation.domain.ReconciliationBreak;
import com.ledgerline.reconciliation.domain.ReconciliationErrorCode;
import com.ledgerline.reconciliation.domain.ReconciliationException;
import com.ledgerline.reconciliation.domain.ReportLineClass;
import com.ledgerline.reconciliation.domain.Resolution;
import com.ledgerline.reconciliation.domain.SettlementMatching;
import com.ledgerline.reconciliation.domain.SubjectType;
import com.ledgerline.reconciliation.persistence.BreakRepository;
import com.ledgerline.reconciliation.persistence.BreakRepository.NewBreak;
import com.ledgerline.reconciliation.persistence.ExpectationRepository;
import com.ledgerline.reconciliation.persistence.ExpectationRepository.Pending;
import com.ledgerline.reconciliation.persistence.ExpectationRepository.Type;
import com.ledgerline.reconciliation.persistence.ReferenceRepository;
import com.ledgerline.reconciliation.persistence.StagedLineRepository;
import com.ledgerline.reconciliation.persistence.StagedLineRepository.Staged;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.List;
import java.util.Optional;
import java.util.OptionalLong;
import org.springframework.stereotype.Component;

/**
 * Reconciles a processor settlement report against the settlement items of Ledgerline's closed
 * batches. The matching key is the line's merchant reference: the processor idempotency key of the
 * confirmed capture or refund, which leads, within the report's integration and ledger, to exactly
 * one settlement item. Each line is classified once ({@link SettlementMatching}); each item is
 * claimed by at most one line (a unique index).
 *
 * <p>An item of the report's date that no line claims becomes a pending expectation. It is cleared
 * when a later report shows the item (a TIMING line, auto-resolved), and becomes a
 * MISSING_IN_REPORT break when a report dated at least the grace period later is reconciled without
 * it. A TIMING line that shows an item before its own date claims the item and stays an open TIMING
 * break until the report of the item's own date is reconciled, which resolves it: this covers items
 * the processor settled on their date while Ledgerline settled them late, in the next batch.
 * Settlement reports post nothing.
 */
@Component
class SettlementReportReconciler {

  private final StagedLineRepository lines;
  private final ReferenceRepository references;
  private final ExpectationRepository expectations;
  private final BreakRepository breakRecords;
  private final BreakService breaks;
  private final ReconciliationProperties properties;
  private final Clock clock;

  SettlementReportReconciler(
      StagedLineRepository lines,
      ReferenceRepository references,
      ExpectationRepository expectations,
      BreakRepository breakRecords,
      BreakService breaks,
      ReconciliationProperties properties,
      Clock clock) {
    this.lines = lines;
    this.references = references;
    this.expectations = expectations;
    this.breakRecords = breakRecords;
    this.breaks = breaks;
    this.properties = properties;
    this.clock = clock;
  }

  void reconcile(ReconcileContext ctx) {
    String source = ctx.file().source();
    if (references.batches(ctx.ledgerId(), source, ctx.currency(), ctx.businessDate()).stream()
        .anyMatch(b -> !"CLOSED".equals(b.status()))) {
      throw new ReconciliationException(
          ReconciliationErrorCode.RECONCILIATION_NOT_READY,
          "the %s settlement batch of %s for %s is not closed yet"
              .formatted(source, ctx.currency(), ctx.businessDate()));
    }
    for (Staged<ReportLine> staged : lines.reportLines(ctx.fileId())) {
      classify(ctx, staged);
    }
    promoteMissing(ctx);
    expectUnclaimed(ctx);
  }

  private void classify(ReconcileContext ctx, Staged<ReportLine> staged) {
    ReportLine line = staged.line();
    Optional<ExpectedItem> item =
        references.itemForKey(ctx.ledgerId(), ctx.file().source(), line.merchantReference());
    boolean claimed = item.map(i -> lines.itemClaimed(i.itemId())).orElse(false);
    ReportLineClass cls = SettlementMatching.classify(line, item, claimed);
    lines.classifyReportLine(
        staged.id(),
        cls,
        cls.claimsItem() ? item.map(ExpectedItem::itemId) : Optional.empty(),
        now());
    boolean wasExpected =
        cls.claimsItem() && expectations.clear(Type.SETTLEMENT_ITEM, item.get().itemId(), now());
    if (cls == ReportLineClass.MATCHED) {
      return;
    }
    BreakKind kind = cls.breakKind().orElseThrow();
    boolean aboutLine = !cls.claimsItem();
    OptionalLong expected = OptionalLong.empty();
    OptionalLong actual = OptionalLong.empty();
    switch (cls) {
      case AMOUNT_MISMATCH, TIMING, CURRENCY_MISMATCH -> {
        expected = OptionalLong.of(item.get().grossMinor());
        actual = OptionalLong.of(line.grossMinor());
      }
      case FEE_MISMATCH -> {
        expected = OptionalLong.of(item.get().feeMinor());
        actual = OptionalLong.of(line.feeMinor());
      }
      default -> actual = OptionalLong.of(line.grossMinor());
    }
    Optional<ReconciliationBreak> opened =
        breaks.open(
            new NewBreak(
                ctx.ledgerId(),
                ctx.currency(),
                FileKind.SETTLEMENT_REPORT,
                kind,
                Optional.of(ctx.fileId()),
                Optional.of(staged.id()),
                aboutLine ? SubjectType.REPORT_LINE : SubjectType.SETTLEMENT_ITEM,
                aboutLine ? Optional.of(staged.id()) : item.map(ExpectedItem::itemId),
                expected,
                actual,
                Optional.of(detail(cls, line, item)),
                "SR:" + staged.id()));
    if (cls == ReportLineClass.TIMING && wasExpected && opened.isPresent()) {
      breaks.resolveAutomatically(
          opened.get().id(),
          Resolution.AUTO_TIMING,
          "missing from the %s report, shown on the %s report"
              .formatted(item.get().settlementDate(), ctx.businessDate()),
          ctx.principal());
    }
  }

  private void promoteMissing(ReconcileContext ctx) {
    List<Pending> due =
        expectations.lockDue(
            ctx.ledgerId(),
            Type.SETTLEMENT_ITEM,
            ctx.currency(),
            Optional.of(ctx.file().source()),
            ctx.businessDate().minusDays(properties.missingGraceDays()));
    for (Pending p : due) {
      if (!p.expectedOn().isBefore(ctx.businessDate())) {
        continue;
      }
      breaks
          .open(
              new NewBreak(
                  ctx.ledgerId(),
                  ctx.currency(),
                  FileKind.SETTLEMENT_REPORT,
                  BreakKind.MISSING_IN_REPORT,
                  Optional.of(p.fileId()),
                  Optional.empty(),
                  SubjectType.SETTLEMENT_ITEM,
                  Optional.of(p.subjectId()),
                  OptionalLong.of(p.expectedMinor()),
                  OptionalLong.empty(),
                  Optional.of(
                      "settled by Ledgerline on %s; absent from the reports through %s"
                          .formatted(p.expectedOn(), ctx.businessDate())),
                  "SR-MISSING:" + p.subjectId()))
          .ifPresent(
              b -> expectations.markBreak(Type.SETTLEMENT_ITEM, p.subjectId(), b.id(), now()));
    }
  }

  private void expectUnclaimed(ReconcileContext ctx) {
    List<ExpectedItem> items =
        references.closedItems(
            ctx.ledgerId(), ctx.file().source(), ctx.currency(), ctx.businessDate());
    List<java.util.UUID> unclaimed =
        lines.unclaimedItems(items.stream().map(ExpectedItem::itemId).toList());
    for (ExpectedItem item : items) {
      Optional<ReconciliationBreak> early = breakRecords.lockOpen(BreakKind.TIMING, item.itemId());
      if (early.isPresent()) {
        breaks.resolveAutomatically(
            early.get().id(),
            Resolution.AUTO_TIMING,
            "shown on an earlier report than its own %s report".formatted(ctx.businessDate()),
            ctx.principal());
        continue;
      }
      if (!unclaimed.contains(item.itemId())) {
        continue;
      }
      expectations.insertIfAbsent(
          Type.SETTLEMENT_ITEM,
          item.itemId(),
          ctx.ledgerId(),
          ctx.currency(),
          ctx.file().source(),
          ctx.fileId(),
          ctx.businessDate(),
          item.grossMinor(),
          now());
    }
  }

  private static String detail(ReportLineClass cls, ReportLine line, Optional<ExpectedItem> item) {
    return switch (cls) {
      case UNEXPECTED_IN_REPORT ->
          "no settled capture or refund of this integration has key " + line.merchantReference();
      case DUPLICATE_IN_REPORT ->
          "the item of " + line.merchantReference() + " is already reported";
      case CURRENCY_MISMATCH ->
          "reported in %s; settled in %s".formatted(line.currency(), item.get().currency());
      case TIMING ->
          "reported for %s; settled by Ledgerline on %s"
              .formatted(line.settlementDate(), item.get().settlementDate());
      case AMOUNT_MISMATCH -> "gross differs";
      case FEE_MISMATCH -> "fee differs";
      case MATCHED -> "matched";
    };
  }

  private Instant now() {
    return clock.instant().truncatedTo(ChronoUnit.MICROS);
  }
}
