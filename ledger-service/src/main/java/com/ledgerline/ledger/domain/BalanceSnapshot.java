package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.Money;

/** An account's current posted, pending and available balances at a balance version. */
public record BalanceSnapshot(
    AccountId accountId, Money posted, Money pending, Money available, long version) {

  public static BalanceSnapshot of(Account account, AccountBalance balance) {
    if (!account.id().equals(balance.accountId())) {
      throw new IllegalArgumentException("Balance does not belong to account " + account.id());
    }
    Balances b = balance.sums().balances(account.normalBalance());
    return new BalanceSnapshot(
        account.id(),
        Money.of(b.posted(), account.currency()),
        Money.of(b.pending(), account.currency()),
        Money.of(b.available(), account.currency()),
        balance.version());
  }
}
