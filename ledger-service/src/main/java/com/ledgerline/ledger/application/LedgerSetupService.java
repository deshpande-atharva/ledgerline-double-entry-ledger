package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountSpec;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.Ledger;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.persistence.AccountBalanceRepository;
import com.ledgerline.ledger.persistence.AccountRepository;
import com.ledgerline.ledger.persistence.CurrencyRepository;
import com.ledgerline.ledger.persistence.LedgerRepository;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Clock;
import java.util.LinkedHashMap;
import java.util.Map;
import org.springframework.dao.DataAccessException;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/** Creates ledgers with their chart of accounts, and opens further accounts. */
@Service
public class LedgerSetupService {

  private final CurrencyRepository currencies;
  private final LedgerRepository ledgers;
  private final AccountRepository accounts;
  private final AccountBalanceRepository balances;
  private final PeriodService periods;
  private final Clock clock;
  private final DatabaseRejections rejections;

  LedgerSetupService(
      CurrencyRepository currencies,
      LedgerRepository ledgers,
      AccountRepository accounts,
      AccountBalanceRepository balances,
      PeriodService periods,
      Clock clock,
      DatabaseRejections rejections) {
    this.rejections = rejections;
    this.currencies = currencies;
    this.ledgers = ledgers;
    this.accounts = accounts;
    this.balances = balances;
    this.periods = periods;
    this.clock = clock;
  }

  /**
   * Creates a ledger, the template chart of accounts in its default currency, and open accounting
   * periods for the current and the next UTC calendar month.
   */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public LedgerChart createLedger(String name, CurrencyCode defaultCurrency) {
    requireSupported(defaultCurrency);
    Ledger ledger = new Ledger(LedgerId.random(), name, defaultCurrency);
    ledgers.insert(ledger);
    Map<String, Account> chart = new LinkedHashMap<>();
    for (AccountSpec spec : ChartOfAccountsTemplate.accountsFor(defaultCurrency)) {
      Account account = spec.toAccount(AccountId.random(), ledger.id());
      insertWithBalance(account);
      chart.put(account.code(), account);
    }
    periods.openInitialPeriods(ledger.id(), clock.instant());
    return new LedgerChart(ledger, chart);
  }

  /** Opens an account, with a zero balance row, in an existing ledger. */
  @Transactional(isolation = Isolation.READ_COMMITTED)
  public Account openAccount(LedgerId ledgerId, AccountSpec spec) {
    if (ledgers.find(ledgerId).isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.LEDGER_NOT_FOUND, "ledger " + ledgerId + " does not exist");
    }
    requireSupported(spec.currency());
    Account account = spec.toAccount(AccountId.random(), ledgerId);
    insertWithBalance(account);
    return account;
  }

  private void insertWithBalance(Account account) {
    try {
      accounts.insert(account);
      balances.insertInitial(account);
    } catch (DataAccessException e) {
      throw rejections.translate(e);
    }
  }

  private void requireSupported(CurrencyCode currency) {
    if (currencies.find(currency).isEmpty()) {
      throw new LedgerException(
          LedgerErrorCode.UNSUPPORTED_CURRENCY, "currency " + currency + " is not supported");
    }
  }
}
