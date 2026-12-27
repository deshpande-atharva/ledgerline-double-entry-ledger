package com.ledgerline.verification;

import com.ledgerline.approvals.application.ApprovalConsistencyReader;
import com.ledgerline.ledger.application.LedgerConsistencyReader;
import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.AccountState;
import com.ledgerline.ledger.domain.ConsistencyIssue;
import com.ledgerline.ledger.domain.EntryTotals;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.application.PaymentConsistencyReader;
import com.ledgerline.payments.domain.ReviewSeverity;
import com.ledgerline.payouts.application.PayoutConsistencyReader;
import com.ledgerline.payouts.application.PayoutIntegrityIncidents;
import com.ledgerline.reconciliation.application.ReconciliationConsistencyReader;
import com.ledgerline.reconciliation.domain.BreakKind;
import com.ledgerline.settlement.application.SettlementConsistencyReader;
import com.ledgerline.webhooks.application.WebhookReviewItems;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.Gauge;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.UUID;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.atomic.AtomicInteger;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.TransactionDefinition;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Re-checks a ledger's invariants independently of the posting path. All checks of one run read
 * from a single READ ONLY, REPEATABLE READ transaction, so they describe one consistent point in
 * time even while postings continue: a balance row and the entries it summarises are never read at
 * different moments.
 */
@Service
public class VerificationService {

  static final int MAX_VIOLATIONS_PER_CHECK = 100;
  private static final String HOLD_STATE_MISMATCH = "HOLD_STATE_MISMATCH";

  private record Snapshot(
      String isolation,
      long transactions,
      long entries,
      long accounts,
      List<Violation> violations,
      List<Warning> warnings) {}

  private final LedgerConsistencyReader reader;
  private final PaymentConsistencyReader payments;
  private final WebhookReviewItems webhooks;
  private final SettlementConsistencyReader settlement;
  private final PayoutConsistencyReader payouts;
  private final PayoutIntegrityIncidents payoutIncidents;
  private final ReconciliationConsistencyReader reconciliation;
  private final ApprovalConsistencyReader approvals;
  private final LedgerQueryService ledgers;
  private final VerificationRunRepository runs;
  private final TransactionTemplate snapshotTransaction;
  private final Clock clock;
  private final MeterRegistry registry;
  private final Counter violationCounter;
  private final Map<UUID, AtomicInteger> violationGauges = new ConcurrentHashMap<>();
  private final Duration statementTimeout;

  VerificationService(
      LedgerConsistencyReader reader,
      PaymentConsistencyReader payments,
      WebhookReviewItems webhooks,
      SettlementConsistencyReader settlement,
      PayoutConsistencyReader payouts,
      PayoutIntegrityIncidents payoutIncidents,
      ReconciliationConsistencyReader reconciliation,
      ApprovalConsistencyReader approvals,
      LedgerQueryService ledgers,
      VerificationRunRepository runs,
      PlatformTransactionManager transactionManager,
      Clock clock,
      MeterRegistry registry,
      @Value("${ledgerline.verification.statement-timeout:5m}") Duration statementTimeout) {
    this.reader = reader;
    this.payments = payments;
    this.webhooks = webhooks;
    this.settlement = settlement;
    this.payouts = payouts;
    this.payoutIncidents = payoutIncidents;
    this.reconciliation = reconciliation;
    this.approvals = approvals;
    this.statementTimeout = statementTimeout;
    this.ledgers = ledgers;
    this.runs = runs;
    this.clock = clock;
    this.registry = registry;
    this.snapshotTransaction = new TransactionTemplate(transactionManager);
    this.snapshotTransaction.setIsolationLevel(TransactionDefinition.ISOLATION_REPEATABLE_READ);
    this.snapshotTransaction.setReadOnly(true);
    this.violationCounter =
        Counter.builder("ledger.verification.violations")
            .description("Invariant violations found by verification runs")
            .register(registry);
  }

  /** Verifies one ledger, records the run and returns it. */
  public VerificationRun run(LedgerId ledgerId, VerificationRun.Trigger trigger, UUID requestedBy) {
    if (ledgers.ledger(ledgerId).isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.LEDGER_NOT_FOUND, "ledger " + ledgerId + " does not exist");
    }
    Timer.Sample sample = Timer.start(registry);
    Instant startedAt = clock.instant().truncatedTo(ChronoUnit.MICROS);
    Snapshot snapshot = snapshotTransaction.execute(status -> check(ledgerId));
    Instant finishedAt = clock.instant().truncatedTo(ChronoUnit.MICROS);
    VerificationRun run =
        new VerificationRun(
            UUID.randomUUID(),
            ledgerId.value(),
            trigger,
            Optional.ofNullable(requestedBy),
            startedAt,
            finishedAt,
            snapshot.violations().isEmpty()
                ? VerificationRun.Status.PASSED
                : VerificationRun.Status.FAILED,
            snapshot.isolation(),
            snapshot.transactions(),
            snapshot.entries(),
            snapshot.accounts(),
            snapshot.violations(),
            snapshot.warnings());
    runs.insert(run);
    violationCounter.increment(run.violations().size());
    gauge(ledgerId.value()).set(run.violations().size());
    sample.stop(
        Timer.builder("ledger.verification.duration")
            .description("Duration of verification runs")
            .tag("status", run.status().name().toLowerCase())
            .register(registry));
    return run;
  }

  public Optional<VerificationRun> find(UUID runId) {
    return runs.find(runId);
  }

  private Snapshot check(LedgerId ledgerId) {
    reader.setStatementTimeout(statementTimeout);
    String isolation = reader.isolationLevel();
    List<AccountState> states = reader.accountStates(ledgerId);
    List<EntryTotals> totals = reader.entryTotals(ledgerId);
    long transactions = reader.transactionCount(ledgerId);
    List<Violation> violations = new ArrayList<>();
    add(
        violations,
        InvariantChecks.trialBalance("posted_trial_balance", reader.postedNetByCurrency(ledgerId)));
    add(
        violations,
        InvariantChecks.trialBalance(
            "pending_trial_balance", reader.pendingNetByCurrency(ledgerId)));
    add(violations, InvariantChecks.materializedBalances(states, totals));
    add(violations, InvariantChecks.noNegativeAvailable(states));
    add(
        violations,
        reader.transactionIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK).stream()
            .map(i ->
                new Violation(
                    "INV-01",
                    "transaction_balanced",
                    Map.of("transactionId", i.transactionId().toString(), "reason", i.reason())))
            .toList());
    add(
        violations,
        reader.idempotencyKeyIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK).stream()
            .map(i ->
                new Violation(
                    "INV-05",
                    "idempotency_key_reference",
                    Map.of(
                        "apiKeyId", i.apiKeyId().toString(),
                        "idempotencyKey", i.idempotencyKey(),
                        "reason", i.reason())))
            .toList());
    add(
        violations,
        reader.unattributedPostedTransactions(ledgerId, MAX_VIOLATIONS_PER_CHECK).stream()
            .map(id ->
                new Violation(
                    "INV-15", "transaction_attributed", Map.of("transactionId", id.toString())))
            .toList());
    add(
        violations,
        issues("INV-07", "hold_consistent", reader.holdIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-08",
            "reversal_mirrors_target",
            reader.reversalIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-12",
            "no_posting_into_closed_period",
            reader.closedPeriodIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-12",
            "closing_balances_match_entries",
            reader.closingBalanceIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-13",
            "fx_conversion_consistent",
            reader.fxConversionIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-17",
            "card_capture_posted",
            payments.cardCaptureIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-16",
            "effect_only_on_confirmed_outcome",
            payments.unconfirmedEffectIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-18",
            "processor_never_changes",
            payments.processorAssignmentIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    List<ConsistencyIssue> wallet = payments.walletIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK);
    add(
        violations,
        issues(
            "INV-19",
            "wallet_payment_matches_hold",
            wallet.stream().filter(i -> !i.reason().equals(HOLD_STATE_MISMATCH)).toList()));
    add(
        violations,
        issues(
            "INV-25",
            "wallet_payment_state_matches_hold",
            wallet.stream().filter(i -> i.reason().equals(HOLD_STATE_MISMATCH)).toList()));
    add(
        violations,
        issues(
            "INV-21",
            "refunds_within_captured",
            payments.refundLimitIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-22",
            "refund_effect_only_when_confirmed",
            payments.refundEffectIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-35",
            "one_settlement_per_source",
            settlement.duplicateSourceIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-36",
            "settlement_batch_totals_match_items",
            settlement.batchTotalIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-37",
            "settlement_posting_matches_batch",
            settlement.settlementPostingIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-38",
            "processor_receivable_equation",
            settlement.receivableIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-39",
            "one_active_payout_per_source",
            payouts.duplicateActiveItemIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-40",
            "payout_matches_items",
            payouts.payoutTotalIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-40",
            "payout_posting_matches_payout",
            payouts.payoutPostingIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-41",
            "merchant_payable_equation",
            payouts.merchantEquationIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-42",
            "payouts_in_transit_equation",
            payouts.inTransitIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-43",
            "payout_file_matches_payouts",
            payouts.fileTotalIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-44",
            "settlement_clearing_equation",
            reconciliation.clearingIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-45",
            "bank_cash_matches_statement_lines",
            reconciliation.bankCashIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-46",
            "bank_transaction_has_one_line",
            reconciliation.bankTransactionIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-46",
            "statement_line_subjects_consistent",
            reconciliation.lineSubjectIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-47",
            "subject_matched_once",
            reconciliation.multipleMatchIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-48",
            "reconciled_file_fully_classified",
            reconciliation.classificationIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-49",
            "protected_adjustment_approved",
            reader.protectedAdjustmentIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-50",
            "approval_resolution_executed",
            reconciliation.approvalResolutionIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-51",
            "approval_not_decided_by_requester",
            approvals.selfDecidedIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    add(
        violations,
        issues(
            "INV-52",
            "ambiguous_break_has_candidates",
            reconciliation.ambiguousCandidateIssues(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    List<Warning> warnings = new ArrayList<>();
    reconciliation
        .undepositedBatches(ledgerId, MAX_VIOLATIONS_PER_CHECK)
        .forEach(o ->
            warnings.add(
                Warning.of(
                    ReviewSeverity.DEPOSIT_NOT_RECONCILED,
                    Map.of(
                        "batchId", o.subjectId().toString(),
                        "currency", o.currency(),
                        "since", o.since().toString(),
                        "reason", "NO_MATCHED_DEPOSIT_PAST_THRESHOLD"))));
    reconciliation
        .unclearedPayouts(ledgerId, MAX_VIOLATIONS_PER_CHECK)
        .forEach(o ->
            warnings.add(
                Warning.of(
                    ReviewSeverity.PAYOUT_DEBIT_NOT_RECONCILED,
                    Map.of(
                        "payoutId", o.subjectId().toString(),
                        "currency", o.currency(),
                        "since", o.since().toString(),
                        "reason", "NO_MATCHED_DEBIT_PAST_THRESHOLD"))));
    reconciliation
        .overdueBreaks(ledgerId, MAX_VIOLATIONS_PER_CHECK)
        .forEach(b ->
            warnings.add(
                Warning.of(
                    b.kind() == BreakKind.CASH_BALANCE_DIFFERENCE
                        ? ReviewSeverity.CASH_BALANCE_DIFFERENCE
                        : ReviewSeverity.RECONCILIATION_BREAK_OVERDUE,
                    Map.of(
                        "breakId",
                        b.id().toString(),
                        "kind",
                        b.kind().name(),
                        "currency",
                        b.currency(),
                        "since",
                        b.openedAt().toString(),
                        "reason",
                        b.kind() == BreakKind.CASH_BALANCE_DIFFERENCE
                            ? "CLOSING_BALANCE_DIFFERS"
                            : "OPEN_PAST_THRESHOLD"))));
    reconciliation
        .waitingAmbiguousBreaks(ledgerId, MAX_VIOLATIONS_PER_CHECK)
        .forEach(b ->
            warnings.add(
                Warning.of(
                    ReviewSeverity.AMBIGUOUS_MATCH_OVERDUE,
                    Map.of(
                        "breakId", b.id().toString(),
                        "currency", b.currency(),
                        "since", b.openedAt().toString(),
                        "reason", "AMBIGUOUS_MATCH_WAITING"))));
    approvals
        .expiringRequests(ledgerId, MAX_VIOLATIONS_PER_CHECK)
        .forEach(r ->
            warnings.add(
                Warning.of(
                    ReviewSeverity.APPROVAL_EXPIRING,
                    Map.of(
                        "approvalRequestId", r.id().toString(),
                        "action", r.action().name(),
                        "expiresAt", r.expiresAt().toString(),
                        "reason", "PROPOSED_NEAR_EXPIRY"))));
    reconciliation
        .otherCashMovements(ledgerId)
        .forEach(o ->
            warnings.add(
                Warning.of(
                    ReviewSeverity.BANK_CASH_OTHER_MOVEMENTS,
                    Map.of(
                        "accountId", o.accountId().toString(),
                        "currency", o.currency(),
                        "otherMinor", Long.toString(o.otherMinor()),
                        "reason", "BANK_CASH_MOVED_WITHOUT_STATEMENT"))));
    payouts
        .submittedOverdue(ledgerId, MAX_VIOLATIONS_PER_CHECK)
        .forEach(p ->
            warnings.add(
                Warning.of(
                    ReviewSeverity.PAYOUT_SUBMITTED_OVERDUE,
                    Map.of(
                        "payoutId", p.id().toString(),
                        "merchantId", p.merchantId().toString(),
                        "since", p.submittedAt().orElseThrow().toString(),
                        "reason", "NO_OUTCOME_PAST_THRESHOLD"))));
    payoutIncidents
        .open(ledgerId, MAX_VIOLATIONS_PER_CHECK)
        .forEach(i -> {
          Map<String, String> detail = new java.util.LinkedHashMap<>();
          detail.put("incidentId", i.id().toString());
          i.payoutId().ifPresent(p -> detail.put("payoutId", p.toString()));
          detail.put("operation", i.operation());
          detail.put("since", i.occurredAt().toString());
          detail.put("reason", "REJECTED_AT_COMMIT");
          warnings.add(Warning.of(ReviewSeverity.PAYOUT_INTEGRITY_INCIDENT, detail));
        });
    payouts
        .eligibleOverdue(ledgerId)
        .forEach(o ->
            warnings.add(
                Warning.of(
                    ReviewSeverity.PAYOUT_ITEMS_OVERDUE,
                    Map.of(
                        "merchantId", o.merchantId().toString(),
                        "dueOn", o.dueOn().toString(),
                        "items", Integer.toString(o.items()),
                        "eligibleMinor", Long.toString(o.eligibleMinor()),
                        "reason", "UNPAID_PAST_PAYOUT_DATE"))));
    settlement
        .overdueItems(ledgerId)
        .forEach(o ->
            warnings.add(
                Warning.of(
                    ReviewSeverity.SETTLEMENT_ITEMS_OVERDUE,
                    Map.of(
                        "processorId", o.processor().id().value().toString(),
                        "processor", o.integrationCode(),
                        "settlingOnOrBefore", o.settlingOnOrBefore().toString(),
                        "items", Long.toString(o.count()),
                        "reason", "UNASSIGNED_PAST_SETTLEMENT_DATE"))));
    payments
        .overdueInFlight(ledgerId, MAX_VIOLATIONS_PER_CHECK)
        .forEach(o ->
            warnings.add(
                Warning.of(
                    ReviewSeverity.PAYMENT_IN_FLIGHT_OVERDUE,
                    Map.of(
                        "paymentId", o.paymentId(),
                        "status", o.status(),
                        "since", o.since().toString(),
                        "reason", o.reason()))));
    warnings.addAll(
        warnings(
            ReviewSeverity.CALLBACK_NEEDS_REVIEW,
            payments.callbackReviewItems(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    warnings.addAll(
        warnings(
            ReviewSeverity.FENCE_NOT_CONFIRMED,
            payments.incompleteFences(ledgerId, MAX_VIOLATIONS_PER_CHECK)));
    webhooks
        .unrecordedDeliveries(ledgerId.value(), MAX_VIOLATIONS_PER_CHECK)
        .forEach(u ->
            warnings.add(
                Warning.of(
                    ReviewSeverity.WEBHOOK_DELIVERY_UNRECORDED,
                    Map.of(
                        "deliveryId", u.deliveryId().toString(),
                        "endpointId", u.endpointId().toString(),
                        "since", u.failedAt().toString(),
                        "reason", "ATTEMPTS_EXHAUSTED_UNRECORDED"))));
    long entries = totals.stream().mapToLong(EntryTotals::entryCount).sum();
    return new Snapshot(isolation, transactions, entries, states.size(), violations, warnings);
  }

  private static List<Warning> warnings(String check, List<ConsistencyIssue> found) {
    return found.stream()
        .map(i -> {
          Map<String, String> details = new java.util.TreeMap<>(i.subject());
          details.put("reason", i.reason());
          return Warning.of(check, details);
        })
        .toList();
  }

  private static List<Violation> issues(
      String invariant, String check, List<ConsistencyIssue> found) {
    return found.stream()
        .map(i -> {
          Map<String, String> details = new java.util.TreeMap<>(i.subject());
          details.put("reason", i.reason());
          return new Violation(invariant, check, details);
        })
        .toList();
  }

  private static void add(List<Violation> all, List<Violation> found) {
    all.addAll(
        found.size() > MAX_VIOLATIONS_PER_CHECK
            ? found.subList(0, MAX_VIOLATIONS_PER_CHECK)
            : found);
  }

  private AtomicInteger gauge(UUID ledgerId) {
    return violationGauges.computeIfAbsent(
        ledgerId,
        id -> {
          AtomicInteger value = new AtomicInteger();
          Gauge.builder("ledger.invariant.violations", value, AtomicInteger::get)
              .description("Violations found by the most recent verification run of a ledger")
              .tag("ledger", id.toString())
              .register(registry);
          return value;
        });
  }
}
