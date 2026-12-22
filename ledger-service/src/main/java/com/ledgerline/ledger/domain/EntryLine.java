package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.Money;
import java.util.Objects;

/** One requested entry of a posting: a debit or credit of a positive amount to an account. */
public record EntryLine(AccountId accountId, Direction direction, Money amount) {

  public EntryLine {
    Objects.requireNonNull(accountId, "accountId");
    Objects.requireNonNull(direction, "direction");
    Objects.requireNonNull(amount, "amount");
  }

  public static EntryLine debit(AccountId accountId, Money amount) {
    return new EntryLine(accountId, Direction.DEBIT, amount);
  }

  public static EntryLine credit(AccountId accountId, Money amount) {
    return new EntryLine(accountId, Direction.CREDIT, amount);
  }
}
