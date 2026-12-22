package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountBalance;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.BalanceSnapshot;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.EntryStatus;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingPlan;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.ledger.domain.PostingRules;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.domain.TransactionStatus;
import com.ledgerline.ledger.persistence.AccountBalanceRepository;
import com.ledgerline.ledger.persistence.AccountRepository;
import com.ledgerline.ledger.persistence.EntryRepository;
import com.ledgerline.ledger.persistence.LedgerRepository;
import com.ledgerline.ledger.persistence.LedgerSqlErrors;
import com.ledgerline.ledger.persistence.TransactionRepository;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.Timer;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.LinkedHashMap;
import java.util.LinkedHashSet;
import java.util.Map;
import java.util.Objects;
import java.util.Set;
import org.springframework.dao.DataAccessException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/** Posts balanced transactions and maintains materialized account balances. */
@Service
public class PostingService {

  private final LedgerRepository ledgers;
  private final AccountRepository accounts;
  private final AccountBalanceRepository balances;
  private final TransactionRepository transactions;
  private final EntryRepository entries;
  private final Clock clock;
  private final Timer lockWait;

  PostingService(
      LedgerRepository ledgers,
      AccountRepository accounts,
      AccountBalanceRepository balances,
      TransactionRepository transactions,
      EntryRepository entries,
      Clock clock,
      MeterRegistry meterRegistry) {
    this.ledgers = ledgers;
    this.accounts = accounts;
    this.balances = balances;
    this.transactions = transactions;
    this.entries = entries;
    this.clock = clock;
    this.lockWait =
        Timer.builder("ledger.posting.lock.wait")
            .description("Time spent acquiring the balance row locks of a posting")
            .register(meterRegistry);
  }

  /**
   * Validates and posts a transaction atomically: locks the balance rows of every affected account,
   * rejects the posting if a no-negative account would go below zero, appends the transaction and
   * its entries, and updates the materialized balances. The transaction is attributed to {@code
   * principal}.
   *
   * @throws LedgerException if the command violates a ledger rule
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public PostingResult post(PrincipalId principal, PostingCommand command) {
    Objects.requireNonNull(principal, "principal");
    try {
      return doPost(principal, command);
    } catch (DataAccessException e) {
      throw LedgerSqlErrors.translate(e).orElseThrow(() -> e);
    }
  }

  private PostingResult doPost(PrincipalId principal, PostingCommand command) {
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

    Map<AccountId, AccountBalance> locked =
        lockWait.record(() -> balances.lockForUpdate(accountIds));
    PostingPlan plan = PostingRules.plan(command, found, locked, EntryStatus.POSTED);

    Instant effectiveAt =
        command.effectiveAtIfSet().orElseGet(clock::instant).truncatedTo(ChronoUnit.MICROS);
    TransactionId transactionId = TransactionId.random();
    long bookingSeq =
        transactions.insert(
            transactionId,
            command.ledgerId(),
            TransactionStatus.POSTED,
            command.description(),
            effectiveAt,
            principal,
            command.externalReference(),
            command.metadataJson());
    entries.insertAll(
        transactionId, command.ledgerId(), effectiveAt, EntryStatus.POSTED, plan.entries());
    balances.updateAll(plan.newBalances().values(), locked);
    transactions.checkDeferredConstraints();

    Map<AccountId, BalanceSnapshot> snapshots = new LinkedHashMap<>();
    locked
        .keySet()
        .forEach(
            id -> snapshots.put(id, BalanceSnapshot.of(found.get(id), plan.newBalances().get(id))));
    return new PostingResult(transactionId, bookingSeq, effectiveAt, snapshots);
  }
}
