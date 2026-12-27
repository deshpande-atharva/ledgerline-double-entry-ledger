package com.ledgerline.reconciliation.application;

import com.ledgerline.ledger.application.BankPostings;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.reconciliation.domain.BreakKind;
import com.ledgerline.reconciliation.domain.CandidateMatching;
import com.ledgerline.reconciliation.domain.CandidateMatching.Rules;
import com.ledgerline.reconciliation.domain.FileKind;
import com.ledgerline.reconciliation.domain.ParsedFile.StatementLine;
import com.ledgerline.reconciliation.domain.ReconciliationBreak;
import com.ledgerline.reconciliation.domain.StatementLineClass;
import com.ledgerline.reconciliation.domain.StatementReferences;
import com.ledgerline.reconciliation.domain.StatementReferences.Deposit;
import com.ledgerline.reconciliation.domain.SubjectType;
import com.ledgerline.reconciliation.persistence.BreakRepository;
import com.ledgerline.reconciliation.persistence.BreakRepository.NewBreak;
import com.ledgerline.reconciliation.persistence.ExpectationRepository;
import com.ledgerline.reconciliation.persistence.ExpectationRepository.Pending;
import com.ledgerline.reconciliation.persistence.ExpectationRepository.Type;
import com.ledgerline.reconciliation.persistence.InboundFileRepository;
import com.ledgerline.reconciliation.persistence.ReferenceRepository;
import com.ledgerline.reconciliation.persistence.ReferenceRepository.Batch;
import com.ledgerline.reconciliation.persistence.ReferenceRepository.PayoutRef;
import com.ledgerline.reconciliation.persistence.StagedLineRepository;
import com.ledgerline.reconciliation.persistence.StagedLineRepository.Staged;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Clock;
import java.time.Instant;
import java.time.LocalDate;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.Set;
import java.util.UUID;
import org.springframework.stereotype.Component;

/**
 * Reconciles a bank statement and recognizes bank cash from it. A processor deposit ({@code
 * STL:<integration>:<date>}) matches the ledger's closed settlement batch of that integration,
 * currency and date when its amount equals the batch's net exactly; a payout debit ({@code
 * PAYOUT:<id>}) matches a PAID payout of the ledger when it debits exactly the payout's amount; a
 * fee line ({@code FEE}) matches when a configured fee rule covers it. Only those three classes
 * post, one transaction per line, at processing time; every other line is a break and moves no
 * money. A bank reference seen before (in this or an earlier statement of the ledger) is a
 * duplicate.
 *
 * <p>Lines whose reference leads nowhere then go through the composite and many-to-one passes of
 * {@link CandidateMatching}: one matched under mutual uniqueness posts exactly as an exact-key
 * match; one with candidates that cannot be matched automatically is an AMBIGUOUS_MATCH break with
 * its candidates stored, and moves no money.
 *
 * <p>After the lines, batch deposits and payout debits that were due and are still missing become
 * pending expectations, and those pending past the grace period become breaks. A deposit or payout
 * debit that a line booked with another amount, or split over several lines, is accounted for by
 * that line's break: its expectation records the break, so it never also becomes a missing break.
 * Last, the ledger's bank cash is compared with the statement's closing balance: bank cash plus the
 * first statement's opening balance plus the amounts of statement lines in open breaks must equal
 * the closing balance. A difference is a CASH_BALANCE_DIFFERENCE break, never an automatic
 * adjustment.
 */
@Component
class BankStatementReconciler {

  private final StagedLineRepository lines;
  private final ReferenceRepository references;
  private final ExpectationRepository expectations;
  private final InboundFileRepository files;
  private final BreakRepository breakRecords;
  private final BreakService breaks;
  private final BankPostings postings;
  private final ReconciliationProperties properties;
  private final ReconciliationMetrics metrics;
  private final MatchCandidates candidates;
  private final Clock clock;

  BankStatementReconciler(
      StagedLineRepository lines,
      ReferenceRepository references,
      ExpectationRepository expectations,
      InboundFileRepository files,
      BreakRepository breakRecords,
      BreakService breaks,
      BankPostings postings,
      ReconciliationProperties properties,
      ReconciliationMetrics metrics,
      MatchCandidates candidates,
      Clock clock) {
    this.lines = lines;
    this.references = references;
    this.expectations = expectations;
    this.files = files;
    this.breakRecords = breakRecords;
    this.breaks = breaks;
    this.postings = postings;
    this.properties = properties;
    this.metrics = metrics;
    this.candidates = candidates;
    this.clock = clock;
  }

  /** The batch deposit or payout debit a mismatched line's break accounts for. */
  private record Accounted(
      Type type, UUID subjectId, String source, LocalDate expectedOn, long expectedMinor) {}

  private record Outcome(
      StatementLineClass cls,
      Optional<UUID> batchId,
      Optional<UUID> payoutId,
      OptionalLong expectedMinor,
      String detail,
      Optional<Accounted> accounted) {

    Outcome(
        StatementLineClass cls,
        Optional<UUID> batchId,
        Optional<UUID> payoutId,
        OptionalLong expectedMinor,
        String detail) {
      this(cls, batchId, payoutId, expectedMinor, detail, Optional.empty());
    }

    static Outcome of(StatementLineClass cls, String detail) {
      return new Outcome(cls, Optional.empty(), Optional.empty(), OptionalLong.empty(), detail);
    }
  }

  void reconcile(ReconcileContext ctx) {
    List<Staged<StatementLine>> staged = lines.statementLines(ctx.fileId());
    Set<String> seen = new HashSet<>();
    Map<String, Long> depositTotals = new HashMap<>();
    Map<String, Integer> depositCounts = new HashMap<>();
    for (Staged<StatementLine> s : staged) {
      String counterparty = s.line().counterpartyReference();
      if (StatementReferences.parseDeposit(counterparty).isPresent()
          && seen.add(s.line().bankReference())) {
        depositTotals.merge(counterparty, s.line().amountMinor(), Math::addExact);
        depositCounts.merge(counterparty, 1, Integer::sum);
      }
    }
    seen.clear();
    List<Unkeyed> unkeyed = new ArrayList<>();
    Set<UUID> claimed = new HashSet<>();
    for (Staged<StatementLine> s : staged) {
      StatementLine line = s.line();
      Outcome outcome =
          !seen.add(line.bankReference())
                  || lines.bankReferenceSeen(ctx.ledgerId(), line.bankReference(), ctx.fileId())
              ? Outcome.of(StatementLineClass.DUPLICATE_LINE, "bank reference seen before")
              : classify(ctx, line, depositTotals, depositCounts);
      if (outcome.cls() == StatementLineClass.UNEXPECTED_CREDIT
          || outcome.cls() == StatementLineClass.UNEXPECTED_DEBIT) {
        unkeyed.add(new Unkeyed(s, outcome));
        continue;
      }
      outcome.batchId().ifPresent(claimed::add);
      outcome.payoutId().ifPresent(claimed::add);
      outcome.accounted().ifPresent(a -> claimed.add(a.subjectId()));
      record(ctx, s, outcome);
    }
    matchUnkeyed(ctx, unkeyed, claimed);
    promoteMissing(
        ctx, Type.BATCH_DEPOSIT, BreakKind.MISSING_DEPOSIT, SubjectType.SETTLEMENT_BATCH);
    promoteMissing(ctx, Type.PAYOUT_DEBIT, BreakKind.MISSING_PAYOUT_DEBIT, SubjectType.PAYOUT);
    expectDue(ctx);
    checkCash(ctx);
  }

  /** A line whose reference led nowhere, with the classification the exact-key pass gave it. */
  private record Unkeyed(Staged<StatementLine> staged, Outcome outcome) {}

  /**
   * The composite and many-to-one passes over the lines whose reference led nowhere. A line matched
   * under mutual uniqueness is recorded exactly as an exact-key match; a line with candidates that
   * cannot be matched automatically is AMBIGUOUS_MATCH with its candidates stored; a line without
   * candidates keeps its exact-key classification.
   */
  private void matchUnkeyed(ReconcileContext ctx, List<Unkeyed> unkeyed, Set<UUID> claimed) {
    if (unkeyed.isEmpty()) {
      return;
    }
    Rules rules = candidates.rules(true);
    int pad = rules.windowBusinessDays() + 2 * (rules.windowBusinessDays() / 5 + 1) + 2;
    LocalDate from = unkeyed.getFirst().staged().line().valueDate();
    LocalDate to = from;
    List<CandidateMatching.Line> open = new ArrayList<>();
    for (Unkeyed u : unkeyed) {
      StatementLine line = u.staged().line();
      from = line.valueDate().isBefore(from) ? line.valueDate() : from;
      to = line.valueDate().isAfter(to) ? line.valueDate() : to;
      String reference = line.counterpartyReference();
      open.add(
          new CandidateMatching.Line(
              u.staged().id(),
              line.lineNo(),
              line.amountMinor(),
              0,
              line.valueDate(),
              StatementReferences.kindHint(reference),
              StatementReferences.integrationHint(reference)
                  .filter(references::integrationExists)));
    }
    List<CandidateMatching.Subject> pool =
        references
            .statementSubjects(
                ctx.ledgerId(), ctx.currency(), from.minusDays(pad), to.plusDays(pad))
            .stream()
            .filter(s -> !claimed.contains(s.id()))
            .toList();
    Map<UUID, CandidateMatching.Decision> decisions = new HashMap<>();
    for (CandidateMatching.Decision d :
        CandidateMatching.decide(
            open, pool, candidates.contested(ctx.ledgerId(), ctx.currency()), rules)) {
      decisions.put(d.line().id(), d);
    }
    for (Unkeyed u : unkeyed) {
      CandidateMatching.Decision d = decisions.get(u.staged().id());
      if (d.autoMatch().isPresent()) {
        CandidateMatching.Subject subject = d.autoMatch().get();
        OptionalLong expected = OptionalLong.of(subject.amountMinor());
        Outcome matched =
            subject.kind() == SubjectType.SETTLEMENT_BATCH
                ? new Outcome(
                    StatementLineClass.DEPOSIT_MATCHED,
                    Optional.of(subject.id()),
                    Optional.empty(),
                    expected,
                    "")
                : new Outcome(
                    StatementLineClass.PAYOUT_MATCHED,
                    Optional.empty(),
                    Optional.of(subject.id()),
                    OptionalLong.of(-subject.amountMinor()),
                    "");
        record(ctx, u.staged(), matched);
      } else if (d.ambiguous()) {
        record(
                ctx,
                u.staged(),
                Outcome.of(
                    StatementLineClass.AMBIGUOUS_MATCH, MatchCandidates.summary(d.candidates())))
            .ifPresent(b -> candidates.store(b.id(), d.candidates(), rules));
      } else {
        record(ctx, u.staged(), u.outcome());
      }
    }
  }

  private Outcome classify(
      ReconcileContext ctx,
      StatementLine line,
      Map<String, Long> depositTotals,
      Map<String, Integer> depositCounts) {
    String counterparty = line.counterpartyReference();
    Optional<Deposit> deposit = StatementReferences.parseDeposit(counterparty);
    if (deposit.isPresent()) {
      List<Batch> closed =
          references
              .batches(
                  ctx.ledgerId(),
                  deposit.get().integrationCode(),
                  ctx.currency(),
                  deposit.get().settlementDate())
              .stream()
              .filter(b -> "CLOSED".equals(b.status()))
              .toList();
      if (closed.size() != 1) {
        return unexpected(line, "no single closed settlement batch for " + counterparty);
      }
      Batch batch = closed.getFirst();
      Optional<UUID> batchId = Optional.of(batch.id());
      Optional<Accounted> accounted =
          Optional.of(
              new Accounted(
                  Type.BATCH_DEPOSIT,
                  batch.id(),
                  batch.integrationCode(),
                  batch.settlementDate(),
                  batch.netMinor()));
      OptionalLong net = OptionalLong.of(batch.netMinor());
      if (lines.batchDeposited(batch.id())) {
        return new Outcome(
            StatementLineClass.DUPLICATE_LINE,
            Optional.empty(),
            Optional.empty(),
            net,
            "the deposit of batch " + batch.id() + " is already matched");
      }
      if (depositCounts.getOrDefault(counterparty, 0) > 1) {
        StatementLineClass cls =
            depositTotals.get(counterparty) == batch.netMinor()
                ? StatementLineClass.DEPOSIT_SPLIT
                : StatementLineClass.DEPOSIT_AMOUNT_MISMATCH;
        return new Outcome(
            cls,
            Optional.empty(),
            Optional.empty(),
            net,
            depositCounts.get(counterparty) + " lines deposit batch " + batch.id(),
            accounted);
      }
      if (line.amountMinor() != batch.netMinor()) {
        return new Outcome(
            StatementLineClass.DEPOSIT_AMOUNT_MISMATCH,
            Optional.empty(),
            Optional.empty(),
            net,
            "batch " + batch.id() + " nets " + batch.netMinor(),
            accounted);
      }
      return new Outcome(StatementLineClass.DEPOSIT_MATCHED, batchId, Optional.empty(), net, "");
    }
    Optional<UUID> payoutId = StatementReferences.parsePayout(counterparty);
    if (payoutId.isPresent()) {
      Optional<PayoutRef> payout =
          references
              .payout(payoutId.get())
              .filter(
                  p -> p.ledgerId().equals(ctx.ledgerId()) && p.currency().equals(ctx.currency()));
      if (payout.isEmpty()) {
        return unexpected(line, "no payout " + payoutId.get() + " in the ledger and currency");
      }
      OptionalLong amount = OptionalLong.of(payout.get().amountMinor());
      if (lines.payoutCleared(payout.get().id())) {
        return new Outcome(
            StatementLineClass.DUPLICATE_LINE,
            Optional.empty(),
            Optional.empty(),
            amount,
            "the debit of payout " + payout.get().id() + " is already matched");
      }
      if (!"PAID".equals(payout.get().status())) {
        return new Outcome(
            StatementLineClass.PAYOUT_NOT_PAID,
            Optional.empty(),
            Optional.empty(),
            amount,
            "payout is " + payout.get().status());
      }
      if (-line.amountMinor() != payout.get().amountMinor()) {
        return new Outcome(
            StatementLineClass.PAYOUT_AMOUNT_MISMATCH,
            Optional.empty(),
            Optional.empty(),
            amount,
            "payout amount " + payout.get().amountMinor(),
            Optional.of(
                new Accounted(
                    Type.PAYOUT_DEBIT,
                    payout.get().id(),
                    ctx.file().source(),
                    payout.get().payoutDate(),
                    -payout.get().amountMinor())));
      }
      return new Outcome(StatementLineClass.PAYOUT_MATCHED, Optional.empty(), payoutId, amount, "");
    }
    if (StatementReferences.FEE.equals(counterparty)) {
      boolean expected =
          properties.bankFeeRules().stream()
              .anyMatch(
                  r -> r.matches(ctx.file().source(), line.description(), line.amountMinor()));
      return expected
          ? Outcome.of(StatementLineClass.FEE_MATCHED, "")
          : Outcome.of(StatementLineClass.UNEXPLAINED_FEE, "no fee rule covers this line");
    }
    return unexpected(line, "no matching key");
  }

  private static Outcome unexpected(StatementLine line, String detail) {
    return Outcome.of(
        line.amountMinor() > 0
            ? StatementLineClass.UNEXPECTED_CREDIT
            : StatementLineClass.UNEXPECTED_DEBIT,
        detail);
  }

  private Optional<ReconciliationBreak> record(
      ReconcileContext ctx, Staged<StatementLine> s, Outcome outcome) {
    StatementLine line = s.line();
    Optional<UUID> transaction = Optional.empty();
    boolean late = false;
    if (outcome.cls().posts()) {
      LedgerId ledgerId = LedgerId.of(ctx.ledgerId());
      CurrencyCode currency = CurrencyCode.of(ctx.currency());
      String description = "Bank line " + line.bankReference() + " of " + line.valueDate();
      String reference = "bank-line:" + s.id();
      TransactionId posted =
          switch (outcome.cls()) {
            case DEPOSIT_MATCHED ->
                postings.postDeposit(
                    ctx.principal(),
                    ledgerId,
                    currency,
                    line.amountMinor(),
                    description,
                    reference);
            case PAYOUT_MATCHED ->
                postings.postPayoutCleared(
                    ctx.principal(),
                    ledgerId,
                    currency,
                    line.amountMinor(),
                    description,
                    reference);
            default ->
                postings.postFee(
                    ctx.principal(),
                    ledgerId,
                    currency,
                    line.amountMinor(),
                    description,
                    reference);
          };
      transaction = Optional.of(posted.value());
      metrics.cashPosted(outcome.cls().name(), ctx.currency());
      if (outcome.cls() == StatementLineClass.DEPOSIT_MATCHED) {
        UUID batchId = outcome.batchId().orElseThrow();
        boolean pending = expectations.clear(Type.BATCH_DEPOSIT, batchId, now());
        late =
            pending
                || references
                    .batch(batchId)
                    .map(b -> line.valueDate().isAfter(b.settlementDate()))
                    .orElse(false);
        breakRecords
            .lockOpen(BreakKind.MISSING_DEPOSIT, batchId)
            .ifPresent(b ->
                breaks.resolveAutomatically(
                    b.id(),
                    com.ledgerline.reconciliation.domain.Resolution.MATCHED_LATER,
                    "deposit matched on the " + ctx.businessDate() + " statement",
                    ctx.principal()));
      } else if (outcome.cls() == StatementLineClass.PAYOUT_MATCHED) {
        UUID payoutId = outcome.payoutId().orElseThrow();
        expectations.clear(Type.PAYOUT_DEBIT, payoutId, now());
        breakRecords
            .lockOpen(BreakKind.MISSING_PAYOUT_DEBIT, payoutId)
            .ifPresent(b ->
                breaks.resolveAutomatically(
                    b.id(),
                    com.ledgerline.reconciliation.domain.Resolution.MATCHED_LATER,
                    "debit matched on the " + ctx.businessDate() + " statement",
                    ctx.principal()));
      }
    }
    lines.classifyStatementLine(
        s.id(), outcome.cls(), outcome.batchId(), outcome.payoutId(), transaction, late, now());
    Optional<ReconciliationBreak> opened =
        outcome
            .cls()
            .breakKind()
            .flatMap(kind ->
                breaks.open(
                    new NewBreak(
                        ctx.ledgerId(),
                        ctx.currency(),
                        FileKind.BANK_STATEMENT,
                        kind,
                        Optional.of(ctx.fileId()),
                        Optional.of(s.id()),
                        SubjectType.STATEMENT_LINE,
                        Optional.of(s.id()),
                        outcome.expectedMinor(),
                        OptionalLong.of(line.amountMinor()),
                        Optional.of(outcome.detail().isEmpty() ? kind.name() : outcome.detail()),
                        "BS:" + s.id())));
    opened.ifPresent(b -> outcome.accounted().ifPresent(a -> account(ctx, a, b.id())));
    return opened;
  }

  private void account(ReconcileContext ctx, Accounted a, UUID breakId) {
    expectations.insertIfAbsent(
        a.type(),
        a.subjectId(),
        ctx.ledgerId(),
        ctx.currency(),
        a.source(),
        ctx.fileId(),
        a.expectedOn(),
        a.expectedMinor(),
        now());
    if (expectations.pending(a.type(), a.subjectId())) {
      expectations.markBreak(a.type(), a.subjectId(), breakId, now());
    }
  }

  private void promoteMissing(
      ReconcileContext ctx, Type type, BreakKind kind, SubjectType subjectType) {
    List<Pending> due =
        expectations.lockDue(
            ctx.ledgerId(),
            type,
            ctx.currency(),
            Optional.empty(),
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
                  FileKind.BANK_STATEMENT,
                  kind,
                  Optional.of(ctx.fileId()),
                  Optional.empty(),
                  subjectType,
                  Optional.of(p.subjectId()),
                  OptionalLong.of(p.expectedMinor()),
                  OptionalLong.empty(),
                  Optional.of(
                      "expected from %s; absent from the statements through %s"
                          .formatted(p.expectedOn(), ctx.businessDate())),
                  "BS-MISSING:" + type + ":" + p.subjectId()))
          .ifPresent(b -> expectations.markBreak(type, p.subjectId(), b.id(), now()));
    }
  }

  private void expectDue(ReconcileContext ctx) {
    for (Batch b :
        references.undepositedBatches(ctx.ledgerId(), ctx.currency(), ctx.businessDate())) {
      expectations.insertIfAbsent(
          Type.BATCH_DEPOSIT,
          b.id(),
          ctx.ledgerId(),
          ctx.currency(),
          b.integrationCode(),
          ctx.fileId(),
          b.settlementDate(),
          b.netMinor(),
          now());
    }
    for (PayoutRef p :
        references.unclearedPayouts(ctx.ledgerId(), ctx.currency(), ctx.businessDate())) {
      expectations.insertIfAbsent(
          Type.PAYOUT_DEBIT,
          p.id(),
          ctx.ledgerId(),
          ctx.currency(),
          ctx.file().source(),
          ctx.fileId(),
          p.payoutDate(),
          -p.amountMinor(),
          now());
    }
  }

  private void checkCash(ReconcileContext ctx) {
    long closing = ctx.file().closingBalanceMinor().orElseThrow();
    long anchor = files.earliestOpening(ctx.ledgerId(), ctx.currency()).orElse(0);
    long cash = references.bankCash(ctx.ledgerId(), ctx.currency()).orElse(0);
    long unrecognized = breakRecords.openStatementLineAmount(ctx.ledgerId(), ctx.currency());
    metrics.unmatchedCash(Math.absExact(unrecognized));
    long explained = Math.addExact(Math.addExact(anchor, cash), unrecognized);
    if (explained == closing) {
      return;
    }
    breaks.open(
        new NewBreak(
            ctx.ledgerId(),
            ctx.currency(),
            FileKind.BANK_STATEMENT,
            BreakKind.CASH_BALANCE_DIFFERENCE,
            Optional.of(ctx.fileId()),
            Optional.empty(),
            SubjectType.BANK_CASH,
            Optional.empty(),
            OptionalLong.of(closing),
            OptionalLong.of(explained),
            Optional.of(
                "closing %d; bank cash %d + first opening %d + unrecognized lines %d = %d"
                    .formatted(closing, cash, anchor, unrecognized, explained)),
            "CASH:" + ctx.fileId()));
  }

  private Instant now() {
    return clock.instant().truncatedTo(ChronoUnit.MICROS);
  }
}
