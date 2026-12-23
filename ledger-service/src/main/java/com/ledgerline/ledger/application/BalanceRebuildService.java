package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.BalanceDifference;
import com.ledgerline.ledger.domain.BalanceRebuild;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.ledger.persistence.AccountBalanceRepository;
import com.ledgerline.ledger.persistence.BalanceRebuildRepository;
import com.ledgerline.ledger.persistence.ConsistencyQueries;
import com.ledgerline.ledger.persistence.LedgerRepository;
import io.micrometer.core.instrument.Counter;
import io.micrometer.core.instrument.MeterRegistry;
import java.time.Clock;
import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.Optional;
import java.util.UUID;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Rebuilds a ledger's materialized balances from its journal. VERIFY compares every balance row
 * with the balance rebuilt from its entries in one snapshot and changes nothing. REPAIR is allowed
 * only when there is drift: it locks the drifting balance rows in ascending account order (the
 * posting lock order), recomputes them from the entries visible once locked, rewrites the rows that
 * still differ and records their values before and after. Every run is recorded.
 */
@Service
public class BalanceRebuildService {

  private static final Logger log = LoggerFactory.getLogger(BalanceRebuildService.class);

  private final ConsistencyQueries queries;
  private final AccountBalanceRepository balances;
  private final BalanceRebuildRepository rebuilds;
  private final LedgerRepository ledgers;
  private final Clock clock;
  private final Duration statementTimeout;
  private final Counter repairedAccounts;

  BalanceRebuildService(
      ConsistencyQueries queries,
      AccountBalanceRepository balances,
      BalanceRebuildRepository rebuilds,
      LedgerRepository ledgers,
      Clock clock,
      MeterRegistry meters,
      @Value("${ledgerline.verification.statement-timeout:5m}") Duration statementTimeout) {
    this.queries = queries;
    this.balances = balances;
    this.rebuilds = rebuilds;
    this.ledgers = ledgers;
    this.clock = clock;
    this.statementTimeout = statementTimeout;
    this.repairedAccounts =
        Counter.builder("ledger.balance.repairs")
            .description("Balance rows rewritten from the journal by a balance rebuild repair")
            .register(meters);
  }

  /** Reports every account whose balance row differs from its entries, from one snapshot. */
  @Transactional(isolation = Isolation.REPEATABLE_READ)
  public BalanceRebuild verify(LedgerId ledgerId, PrincipalId principal) {
    Instant started = clock.instant();
    requireLedger(ledgerId);
    queries.setStatementTimeout(statementTimeout);
    List<BalanceDifference> differences = queries.balanceDifferences(ledgerId, null);
    return record(ledgerId, BalanceRebuild.Mode.VERIFY, principal, started, differences, 0);
  }

  /**
   * Rewrites the balance rows that differ from their entries. Rejected with NO_BALANCE_DRIFT when
   * no row differs, before or after locking.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public BalanceRebuild repair(LedgerId ledgerId, PrincipalId principal) {
    Instant started = clock.instant();
    requireLedger(ledgerId);
    queries.setStatementTimeout(statementTimeout);
    List<AccountId> drifting =
        queries.balanceDifferences(ledgerId, null).stream()
            .map(BalanceDifference::accountId)
            .toList();
    if (drifting.isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.NO_BALANCE_DRIFT, "every balance matches its entries; nothing to repair");
    }
    balances.lockForUpdate(drifting);
    List<BalanceDifference> differences = queries.balanceDifferences(ledgerId, drifting);
    if (differences.isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.NO_BALANCE_DRIFT, "the difference resolved before the repair locked it");
    }
    differences.forEach(balances::rewrite);
    repairedAccounts.increment(differences.size());
    log.warn(
        "Balance rebuild repaired {} balance rows of ledger {} from the journal",
        differences.size(),
        ledgerId.value());
    return record(
        ledgerId, BalanceRebuild.Mode.REPAIR, principal, started, differences, differences.size());
  }

  @Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
  public Optional<BalanceRebuild> find(UUID id) {
    return rebuilds.find(id);
  }

  private BalanceRebuild record(
      LedgerId ledgerId,
      BalanceRebuild.Mode mode,
      PrincipalId principal,
      Instant started,
      List<BalanceDifference> differences,
      int repaired) {
    BalanceRebuild rebuild =
        new BalanceRebuild(
            UUID.randomUUID(),
            ledgerId,
            mode,
            principal,
            started,
            clock.instant(),
            queries.accountCount(ledgerId),
            differences,
            repaired);
    rebuilds.insert(rebuild);
    return rebuild;
  }

  private void requireLedger(LedgerId ledgerId) {
    if (ledgers.find(ledgerId).isEmpty()) {
      throw new LedgerException(LedgerErrorCode.LEDGER_NOT_FOUND, "ledger " + ledgerId.value());
    }
  }
}
