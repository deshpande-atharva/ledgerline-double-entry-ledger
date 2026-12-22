package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.CurrencyCode;
import java.util.Objects;

/** The attributes of an account to be opened in a ledger. */
public record AccountSpec(
    String code,
    String name,
    AccountType type,
    NormalBalance normalBalance,
    CurrencyCode currency,
    boolean allowNegative) {

  public AccountSpec {
    Objects.requireNonNull(code, "code");
    Objects.requireNonNull(name, "name");
    Objects.requireNonNull(type, "type");
    Objects.requireNonNull(normalBalance, "normalBalance");
    Objects.requireNonNull(currency, "currency");
  }

  public Account toAccount(AccountId id, LedgerId ledgerId) {
    return new Account(id, ledgerId, code, name, type, normalBalance, currency, allowNegative);
  }
}
