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
    boolean allowNegative,
    SystemRole systemRole) {

  public AccountSpec {
    Objects.requireNonNull(code, "code");
    Objects.requireNonNull(name, "name");
    Objects.requireNonNull(type, "type");
    Objects.requireNonNull(normalBalance, "normalBalance");
    Objects.requireNonNull(currency, "currency");
    if (systemRole == SystemRole.FX_POSITION && !allowNegative) {
      throw new LedgerException(
          LedgerErrorCode.INVALID_SYSTEM_ROLE,
          "an FX position account must allow a negative balance");
    }
  }

  public AccountSpec(
      String code,
      String name,
      AccountType type,
      NormalBalance normalBalance,
      CurrencyCode currency,
      boolean allowNegative) {
    this(code, name, type, normalBalance, currency, allowNegative, null);
  }

  public Account toAccount(AccountId id, LedgerId ledgerId) {
    return new Account(
        id, ledgerId, code, name, type, normalBalance, currency, allowNegative, systemRole);
  }
}
