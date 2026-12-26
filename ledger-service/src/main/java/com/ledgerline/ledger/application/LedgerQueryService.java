package com.ledgerline.ledger.application;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.EntryPage;
import com.ledgerline.ledger.domain.Ledger;
import com.ledgerline.ledger.domain.LedgerEntry;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.ledger.persistence.AccountRepository;
import com.ledgerline.ledger.persistence.CurrencyRepository;
import com.ledgerline.ledger.persistence.EntryRepository;
import com.ledgerline.ledger.persistence.LedgerRepository;
import com.ledgerline.ledger.persistence.TransactionRepository;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.CurrencyUnit;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.concurrent.ConcurrentHashMap;
import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Isolation;
import org.springframework.transaction.annotation.Transactional;

/** Read access to ledgers, accounts, transactions and entries. */
@Service
@Transactional(readOnly = true, isolation = Isolation.READ_COMMITTED)
public class LedgerQueryService {

  public static final int MAX_PAGE_SIZE = 500;

  private final LedgerRepository ledgers;
  private final AccountRepository accounts;
  private final TransactionRepository transactions;
  private final EntryRepository entries;
  private final CurrencyRepository currencies;
  private final Map<CurrencyCode, CurrencyUnit> currencyCache = new ConcurrentHashMap<>();

  LedgerQueryService(
      LedgerRepository ledgers,
      AccountRepository accounts,
      TransactionRepository transactions,
      EntryRepository entries,
      CurrencyRepository currencies) {
    this.ledgers = ledgers;
    this.accounts = accounts;
    this.transactions = transactions;
    this.entries = entries;
    this.currencies = currencies;
  }

  public Optional<Ledger> ledger(LedgerId id) {
    return ledgers.find(id);
  }

  public List<LedgerId> ledgerIds() {
    return ledgers.allIds();
  }

  /** Ledgers created after {@code last} in {@link #ledgerIds()} order. */
  public List<LedgerId> ledgerIdsCreatedAfter(LedgerId last) {
    return ledgers.idsCreatedAfter(last);
  }

  public List<Account> accounts(LedgerId ledgerId) {
    return accounts.findByLedger(ledgerId);
  }

  public Optional<Account> account(AccountId id) {
    return accounts.find(id);
  }

  public Optional<LedgerTransaction> transaction(TransactionId id) {
    return transactions.find(id);
  }

  /** Entries of an account after a version, in version order; at most {@code limit} of them. */
  public EntryPage entries(AccountId accountId, long afterVersion, int limit) {
    if (limit < 1 || limit > MAX_PAGE_SIZE) {
      throw new IllegalArgumentException("limit must be between 1 and " + MAX_PAGE_SIZE);
    }
    if (afterVersion < 0) {
      throw new IllegalArgumentException("afterVersion must not be negative");
    }
    List<LedgerEntry> page = entries.pageByAccount(accountId, afterVersion, limit + 1);
    if (page.size() <= limit) {
      return new EntryPage(page, OptionalLong.empty());
    }
    List<LedgerEntry> items = page.subList(0, limit);
    return new EntryPage(items, OptionalLong.of(items.getLast().accountVersion()));
  }

  /**
   * Supported currencies are seeded by migration and never change at runtime, so they are cached.
   */
  public Optional<CurrencyUnit> currency(CurrencyCode code) {
    CurrencyUnit cached = currencyCache.get(code);
    if (cached != null) {
      return Optional.of(cached);
    }
    Optional<CurrencyUnit> found = currencies.find(code);
    found.ifPresent(unit -> currencyCache.put(code, unit));
    return found;
  }
}
