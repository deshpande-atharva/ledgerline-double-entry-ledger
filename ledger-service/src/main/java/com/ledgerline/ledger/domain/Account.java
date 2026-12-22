package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.CurrencyCode;
import java.util.Objects;
import java.util.Optional;
import java.util.regex.Pattern;

public record Account(
    AccountId id,
    LedgerId ledgerId,
    String code,
    String name,
    AccountType type,
    NormalBalance normalBalance,
    CurrencyCode currency,
    boolean allowNegative,
    SystemRole systemRole) {

  private static final Pattern CODE = Pattern.compile("[A-Z0-9][A-Z0-9_.-]{0,63}");

  public Account {
    Objects.requireNonNull(id, "id");
    Objects.requireNonNull(ledgerId, "ledgerId");
    Objects.requireNonNull(type, "type");
    Objects.requireNonNull(normalBalance, "normalBalance");
    Objects.requireNonNull(currency, "currency");
    if (code == null || !CODE.matcher(code).matches()) {
      throw new IllegalArgumentException("Invalid account code: " + code);
    }
    if (name == null || name.isBlank()) {
      throw new IllegalArgumentException("Account name must not be blank");
    }
  }

  public Account(
      AccountId id,
      LedgerId ledgerId,
      String code,
      String name,
      AccountType type,
      NormalBalance normalBalance,
      CurrencyCode currency,
      boolean allowNegative) {
    this(id, ledgerId, code, name, type, normalBalance, currency, allowNegative, null);
  }

  public Optional<SystemRole> role() {
    return Optional.ofNullable(systemRole);
  }
}
