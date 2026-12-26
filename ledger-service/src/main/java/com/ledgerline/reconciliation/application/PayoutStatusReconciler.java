package com.ledgerline.reconciliation.application;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payouts.application.PayoutOutcomeService;
import com.ledgerline.payouts.domain.ReturnReason;
import com.ledgerline.reconciliation.domain.BreakKind;
import com.ledgerline.reconciliation.domain.FileKind;
import com.ledgerline.reconciliation.domain.ParsedFile.StatusLine;
import com.ledgerline.reconciliation.domain.StatusLineClass;
import com.ledgerline.reconciliation.domain.SubjectType;
import com.ledgerline.reconciliation.persistence.BreakRepository.NewBreak;
import com.ledgerline.reconciliation.persistence.ReferenceRepository;
import com.ledgerline.reconciliation.persistence.ReferenceRepository.PayoutRef;
import com.ledgerline.reconciliation.persistence.StagedLineRepository;
import com.ledgerline.reconciliation.persistence.StagedLineRepository.Staged;
import java.time.Clock;
import java.time.temporal.ChronoUnit;
import java.util.HashSet;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.Set;
import java.util.UUID;
import org.springframework.stereotype.Component;

/**
 * Applies a bank payout status file. A line for a SUBMITTED payout of the file's payout instruction
 * file with the instructed amount drives PAID or RETURNED through the same {@link
 * PayoutOutcomeService} the admin API uses, including the destination invalidation of a return; a
 * line repeating the state the payout is already in changes nothing. Every anomaly is a break and
 * changes nothing: an amount that differs, a payout the instruction file did not contain, a second
 * line for the same payout, and an outcome contradicting the payout's final state. A payout of the
 * instruction file without a line is MISSING_IN_STATUS. Locks: the inbound file row, then each
 * payout row, then the posting engine's.
 */
@Component
class PayoutStatusReconciler {

  private final StagedLineRepository lines;
  private final ReferenceRepository references;
  private final PayoutOutcomeService outcomes;
  private final BreakService breaks;
  private final Clock clock;

  PayoutStatusReconciler(
      StagedLineRepository lines,
      ReferenceRepository references,
      PayoutOutcomeService outcomes,
      BreakService breaks,
      Clock clock) {
    this.lines = lines;
    this.references = references;
    this.outcomes = outcomes;
    this.breaks = breaks;
    this.clock = clock;
  }

  void reconcile(ReconcileContext ctx) {
    UUID payoutFileId = ctx.file().payoutFileId().orElseThrow();
    Set<UUID> reported = new HashSet<>();
    for (Staged<StatusLine> staged : lines.statusLines(ctx.fileId())) {
      StatusLine line = staged.line();
      Optional<PayoutRef> payout =
          references
              .payout(line.payoutId())
              .filter(p -> p.ledgerId().equals(ctx.ledgerId()))
              .filter(p -> p.payoutFileId().equals(Optional.of(payoutFileId)));
      StatusLineClass cls;
      if (payout.isEmpty()) {
        cls = StatusLineClass.UNEXPECTED_IN_STATUS;
      } else if (!reported.add(line.payoutId())) {
        cls = StatusLineClass.DUPLICATE_IN_STATUS;
      } else if (line.amountMinor() != payout.get().amountMinor()) {
        cls = StatusLineClass.AMOUNT_MISMATCH;
      } else {
        cls = apply(ctx, payout.get(), line);
      }
      lines.classifyStatusLine(staged.id(), cls, clock.instant().truncatedTo(ChronoUnit.MICROS));
      if (cls.breakKind().isPresent()) {
        boolean aboutLine = cls == StatusLineClass.UNEXPECTED_IN_STATUS;
        breaks.open(
            new NewBreak(
                ctx.ledgerId(),
                ctx.currency(),
                FileKind.PAYOUT_STATUS,
                cls.breakKind().get(),
                Optional.of(ctx.fileId()),
                Optional.of(staged.id()),
                aboutLine ? SubjectType.STATUS_LINE : SubjectType.PAYOUT,
                Optional.of(aboutLine ? staged.id() : line.payoutId()),
                payout.map(p -> OptionalLong.of(p.amountMinor())).orElse(OptionalLong.empty()),
                OptionalLong.of(line.amountMinor()),
                Optional.of(detail(cls, line, payout)),
                "PS:" + staged.id()));
      }
    }
    for (PayoutRef p : references.payoutsOfFile(payoutFileId)) {
      if (!reported.contains(p.id())) {
        breaks.open(
            new NewBreak(
                ctx.ledgerId(),
                ctx.currency(),
                FileKind.PAYOUT_STATUS,
                BreakKind.MISSING_IN_STATUS,
                Optional.of(ctx.fileId()),
                Optional.empty(),
                SubjectType.PAYOUT,
                Optional.of(p.id()),
                OptionalLong.of(p.amountMinor()),
                OptionalLong.empty(),
                Optional.of(
                    "payout " + p.id() + " is " + p.status() + "; the bank reports nothing"),
                "PS-MISSING:" + ctx.fileId() + ":" + p.id()));
      }
    }
  }

  private StatusLineClass apply(ReconcileContext ctx, PayoutRef payout, StatusLine line) {
    LedgerId ledgerId = LedgerId.of(ctx.ledgerId());
    if ("SUBMITTED".equals(payout.status())) {
      if ("PAID".equals(line.status())) {
        outcomes.markPaid(ledgerId, payout.id(), ctx.principal());
      } else {
        outcomes.markReturned(
            ledgerId,
            payout.id(),
            ReturnReason.valueOf(line.returnReason().orElseThrow()),
            ctx.principal());
      }
      return StatusLineClass.APPLIED;
    }
    boolean same =
        payout.status().equals(line.status()) && payout.returnReason().equals(line.returnReason());
    return same ? StatusLineClass.ALREADY_RECORDED : StatusLineClass.OUTCOME_CONFLICT;
  }

  private static String detail(StatusLineClass cls, StatusLine line, Optional<PayoutRef> payout) {
    return switch (cls) {
      case UNEXPECTED_IN_STATUS ->
          "payout " + line.payoutId() + " is not in the payout instruction file";
      case DUPLICATE_IN_STATUS -> "a second line for payout " + line.payoutId();
      case AMOUNT_MISMATCH -> "the bank reports a different amount; no transition";
      case OUTCOME_CONFLICT ->
          "payout is %s; the bank reports %s"
              .formatted(payout.orElseThrow().status(), line.status());
      case APPLIED, ALREADY_RECORDED -> "";
    };
  }
}
