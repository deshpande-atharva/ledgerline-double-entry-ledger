package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.Money;

/** A historical balance derived from posted entries only. */
public record PostedBalance(
    AccountId accountId, long postedDebits, long postedCredits, Money posted) {

  public static PostedBalance of(Account account, long postedDebits, long postedCredits) {
    long posted =
        new BalanceSums(postedDebits, postedCredits, 0, 0)
            .balances(account.normalBalance())
            .posted();
    return new PostedBalance(
        account.id(), postedDebits, postedCredits, Money.of(posted, account.currency()));
  }
}
