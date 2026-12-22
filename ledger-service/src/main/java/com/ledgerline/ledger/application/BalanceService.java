package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountBalance;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.BalanceDrift;
import com.ledgerline.ledger.domain.BalanceSnapshot;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PostedBalance;
import com.ledgerline.ledger.persistence.AccountBalanceRepository;
import com.ledgerline.ledger.persistence.AccountRepository;
import com.ledgerline.ledger.persistence.EntryRepository;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/**
 * Balance queries. Historical queries are derived from posted entries only: pending amounts are not
 * reconstructed for past points in time.
 */
@Service
@Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
public class BalanceService {

  private final AccountRepository accounts;
  private final AccountBalanceRepository balances;
  private final EntryRepository entries;

  BalanceService(
      AccountRepository accounts, AccountBalanceRepository balances, EntryRepository entries) {
    this.accounts = accounts;
    this.balances = balances;
    this.entries = entries;
  }

  public BalanceSnapshot current(AccountId accountId) {
    Account account = account(accountId);
    AccountBalance balance =
        balances
            .find(accountId)
            .orElseThrow(() -> new IllegalStateException("No balance row for " + accountId));
    return BalanceSnapshot.of(account, balance);
  }

  /** The posted balance after the entry that produced the given account version was applied. */
  public PostedBalance asOfVersion(AccountId accountId, long version) {
    if (version < 0) {
      throw new IllegalArgumentException("Version must not be negative: " + version);
    }
    Account account = account(accountId);
    long[] sums = entries.postedSumsUpToVersion(accountId, version);
    return PostedBalance.of(account, sums[0], sums[1]);
  }

  /** The posted balance counting entries effective at or before the given instant. */
  public PostedBalance asOfEffective(AccountId accountId, Instant instant) {
    Account account = account(accountId);
    long[] sums = entries.postedSumsEffectiveAt(accountId, instant);
    return PostedBalance.of(account, sums[0], sums[1]);
  }

  /** Posted debits minus credits per currency. Every value is zero in a consistent ledger. */
  public Map<CurrencyCode, Long> trialBalance(LedgerId ledgerId) {
    return entries.trialBalance(ledgerId);
  }

  /** Accounts whose materialized balance differs from their entries. Empty when consistent. */
  public List<BalanceDrift> balanceDrift(LedgerId ledgerId) {
    return entries.drift(ledgerId);
  }

  private Account account(AccountId accountId) {
    return accounts
        .find(accountId)
        .orElseThrow(() ->
            new LedgerException(
                LedgerErrorCode.ACCOUNT_NOT_FOUND, "account " + accountId + " does not exist"));
  }
}
