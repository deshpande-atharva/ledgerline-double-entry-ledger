package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountBalance;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountingPeriod;
import com.ledgerline.ledger.domain.BalanceSnapshot;
import com.ledgerline.ledger.domain.Direction;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.EntryStatus;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingPlan;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.ledger.domain.PostingRules;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionKind;
import com.ledgerline.ledger.domain.TransactionStatus;
import com.ledgerline.ledger.persistence.AccountBalanceRepository;
import com.ledgerline.ledger.persistence.AccountRepository;
import com.ledgerline.ledger.persistence.EntryRepository;
import com.ledgerline.ledger.persistence.LedgerRepository;
import com.ledgerline.ledger.persistence.PeriodRepository;
import com.ledgerline.ledger.persistence.TransactionRepository;
import com.ledgerline.shared.money.CurrencyCode;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import java.util.TreeMap;
import java.util.UUID;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.dao.DataAccessException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Posts balanced transactions and maintains materialized account balances. Locks are taken in the
 * global order: the covering accounting period (FOR SHARE), then balance rows in ascending account
 * id. Callers that claim an idempotency key or lock a hold do so before calling in.
 */
@Service
public class PostingService {

  private final LedgerRepository ledgers;
  private final AccountRepository accounts;
  private final AccountBalanceRepository balances;
  private final TransactionRepository transactions;
  private final EntryRepository entries;
  private final PeriodRepository periods;
  private final Clock clock;
  private final Duration futureTolerance;
  private final Timer lockWait;
  private final DatabaseRejections rejections;
  private final LedgerEvents events;

  PostingService(
      LedgerRepository ledgers,
      AccountRepository accounts,
      AccountBalanceRepository balances,
      TransactionRepository transactions,
      EntryRepository entries,
      PeriodRepository periods,
      Clock clock,
      MeterRegistry meterRegistry,
      @Value("${ledgerline.posting.future-effective-tolerance:5m}") Duration futureTolerance,
      DatabaseRejections rejections,
      LedgerEvents events) {
    this.rejections = rejections;
    this.events = events;
    this.ledgers = ledgers;
    this.accounts = accounts;
    this.balances = balances;
    this.transactions = transactions;
    this.entries = entries;
    this.periods = periods;
    this.clock = clock;
    this.futureTolerance = futureTolerance;
    this.lockWait =
        Timer.builder("ledger.posting.lock.wait")
            .description("Time spent acquiring the balance row locks of a posting")
            .register(meterRegistry);
  }

  /**
   * Validates and posts a standard or adjustment transaction atomically: locks the covering open
   * period and the balance rows of every affected account, rejects the posting if a no-negative
   * account would go below zero, appends the transaction and its entries, and updates the
   * materialized balances. The transaction is attributed to {@code principal}.
   *
   * @throws LedgerException if the command violates a ledger rule
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public PostingResult post(PrincipalId principal, PostingCommand command) {
    Objects.requireNonNull(principal, "principal");
    PostingRules.validateDirectPosting(command);
    return record(principal, command, TransactionStatus.POSTED, null, null);
  }

  /**
   * Posts an ADJUSTMENT as the effect of the approval request {@code approvalRequestId}, which may
   * touch protected accounts. Runs in the caller's transaction; the database accepts the adjustment
   * at commit only if that request is then EXECUTED and names this transaction.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public PostingResult postApprovedAdjustment(
      PrincipalId principal, PostingCommand command, UUID approvalRequestId) {
    Objects.requireNonNull(principal, "principal");
    Objects.requireNonNull(approvalRequestId, "approvalRequestId");
    if (command.kind() != TransactionKind.ADJUSTMENT) {
      throw new LedgerException(
          LedgerErrorCode.TRANSACTION_KIND_NOT_ALLOWED, "an approval posts only adjustments");
    }
    PostingRules.validateDirectPosting(command);
    return record(principal, command, TransactionStatus.POSTED, null, approvalRequestId);
  }

  /**
   * Checks an ADJUSTMENT that is to be proposed for approval against every rule that does not
   * depend on balances or periods: kind and reason, accounts in the ledger, currencies and balance.
   * Posts nothing; the approval that executes it checks everything again.
   */
  @Transactional(readOnly = true)
  public void validateAdjustmentProposal(PostingCommand command) {
    if (command.kind() != TransactionKind.ADJUSTMENT) {
      throw new LedgerException(
          LedgerErrorCode.TRANSACTION_KIND_NOT_ALLOWED, "an approval posts only adjustments");
    }
    PostingRules.validateDirectPosting(command);
    if (ledgers.find(command.ledgerId()).isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.LEDGER_NOT_FOUND, "ledger " + command.ledgerId() + " does not exist");
    }
    Set<AccountId> accountIds = new LinkedHashSet<>();
    command.lines().forEach(line -> accountIds.add(line.accountId()));
    PostingRules.validate(command, accounts.findAll(accountIds));
    command.adjustsTransaction().ifPresent(adjusted -> requireInLedger(adjusted, command));
  }

  /**
   * Records a transaction of any kind with entries of the given status (POSTED, or PENDING for a
   * hold authorization). For use by the hold and reversal services inside their transactions.
   */
  PostingResult record(
      PrincipalId principal,
      PostingCommand command,
      TransactionStatus status,
      TransactionId reverses) {
    return record(principal, command, status, reverses, null);
  }

  private PostingResult record(
      PrincipalId principal,
      PostingCommand command,
      TransactionStatus status,
      TransactionId reverses,
      UUID approvalRequestId) {
    try {
      return doRecord(principal, command, status, reverses, approvalRequestId);
    } catch (DataAccessException e) {
      throw rejections.translate(e);
    }
  }

  private PostingResult doRecord(
      PrincipalId principal,
      PostingCommand command,
      TransactionStatus status,
      TransactionId reverses,
      UUID approvalRequestId) {
    if (ledgers.find(command.ledgerId()).isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.LEDGER_NOT_FOUND, "ledger " + command.ledgerId() + " does not exist");
    }
    Set<AccountId> accountIds = new LinkedHashSet<>();
    for (EntryLine line : command.lines()) {
      accountIds.add(line.accountId());
    }
    Map<AccountId, Account> found = accounts.findAll(accountIds);
    PostingRules.validate(command, found);
    if (command.kind() == TransactionKind.ADJUSTMENT && approvalRequestId == null) {
      List<AccountId> protectedAccounts = accounts.protectedAmong(accountIds);
      if (!protectedAccounts.isEmpty()) {
        throw new LedgerException(
            LedgerErrorCode.ADJUSTMENT_REQUIRES_APPROVAL,
            "an adjustment of "
                + protectedAccounts
                + " needs an approved approval request; propose it through the approvals API");
      }
      requireWithinThreshold(command);
    }
    command.adjustsTransaction().ifPresent(adjusted -> requireInLedger(adjusted, command));

    Instant now = clock.instant();
    Instant effectiveAt = command.effectiveAtIfSet().orElse(now).truncatedTo(ChronoUnit.MICROS);
    PostingRules.requireNotInFuture(effectiveAt, now, futureTolerance);
    lockOpenPeriod(command.ledgerId(), effectiveAt);

    Map<AccountId, AccountBalance> locked =
        lockWait.record(() -> balances.lockForUpdate(accountIds));
    EntryStatus entryStatus =
        status == TransactionStatus.PENDING ? EntryStatus.PENDING : EntryStatus.POSTED;
    PostingPlan plan = PostingRules.plan(command, found, locked, entryStatus);

    TransactionId transactionId = TransactionId.random();
    transactions.deferBalancingConstraints();
    long bookingSeq =
        transactions.insert(
            new TransactionRepository.NewTransaction(
                transactionId,
                command.ledgerId(),
                status,
                command.kind(),
                command.description(),
                effectiveAt,
                principal,
                command.externalReference(),
                command.metadataJson(),
                reverses,
                command.adjustsTransactionId(),
                command.reason(),
                approvalRequestId));
    List<UUID> entryIds =
        entries.insertAll(
            transactionId, command.ledgerId(), effectiveAt, entryStatus, plan.entries());
    balances.updateAll(plan.newBalances().values(), locked);
    if (status == TransactionStatus.POSTED) {
      events.transactionPosted(
          transactionId,
          command,
          effectiveAt,
          bookingSeq,
          principal,
          reverses,
          plan.entries(),
          entryIds);
    }
    transactions.checkDeferredConstraints();
    if (command.kind() == TransactionKind.ADJUSTMENT && approvalRequestId == null) {
      transactions.checkUnapprovedAdjustment();
    }

    Map<AccountId, BalanceSnapshot> snapshots = new LinkedHashMap<>();
    locked
        .keySet()
        .forEach(
            id -> snapshots.put(id, BalanceSnapshot.of(found.get(id), plan.newBalances().get(id))));
    return new PostingResult(transactionId, bookingSeq, effectiveAt, snapshots);
  }

  /**
   * Locks the open period covering {@code effectiveAt} FOR SHARE. The insert trigger takes the same
   * lock as a backstop; taking it here first gives a clean error and keeps the period ahead of the
   * balance rows in the lock order.
   */
  void lockOpenPeriod(LedgerId ledgerId, Instant effectiveAt) {
    AccountingPeriod period =
        periods
            .lockCoveringForShare(ledgerId, effectiveAt)
            .orElseThrow(() ->
                new LedgerException(
                    LedgerErrorCode.PERIOD_NOT_FOUND,
                    "no accounting period of ledger " + ledgerId + " covers " + effectiveAt));
    if (!period.open()) {
      throw new LedgerException(
          LedgerErrorCode.PERIOD_CLOSED,
          "the accounting period covering " + effectiveAt + " is closed");
    }
  }

  private void requireWithinThreshold(PostingCommand command) {
    Map<CurrencyCode, Long> debits = new TreeMap<>();
    for (EntryLine line : command.lines()) {
      if (line.direction() == Direction.DEBIT) {
        debits.merge(line.amount().currency(), line.amount().amountMinor(), Math::addExact);
      }
    }
    for (Map.Entry<CurrencyCode, Long> debit : debits.entrySet()) {
      long threshold = accounts.adjustmentThreshold(command.ledgerId(), debit.getKey());
      if (debit.getValue() > threshold) {
        throw new LedgerException(
            LedgerErrorCode.ADJUSTMENT_REQUIRES_APPROVAL,
            "an adjustment of "
                + debit.getValue()
                + " minor units of "
                + debit.getKey().value()
                + " exceeds the ledger's approval threshold of "
                + threshold
                + "; propose it through the approvals API");
      }
    }
  }

  private void requireInLedger(TransactionId adjusted, PostingCommand command) {
    if (!transactions.ledgerOf(adjusted).map(command.ledgerId()::equals).orElse(false)) {
      throw new LedgerException(
          LedgerErrorCode.TRANSACTION_NOT_FOUND,
          "adjusted transaction " + adjusted + " does not exist in this ledger");
    }
  }
}
