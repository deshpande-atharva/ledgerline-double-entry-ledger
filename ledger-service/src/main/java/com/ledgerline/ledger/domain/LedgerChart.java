package com.ledgerline.ledger.domain;

import java.util.Map;
import java.util.Objects;

/** A ledger together with its accounts keyed by account code. */
public record LedgerChart(Ledger ledger, Map<String, Account> accountsByCode) {

  public LedgerChart {
    Objects.requireNonNull(ledger, "ledger");
    accountsByCode = Map.copyOf(accountsByCode);
  }

  public Account account(String code) {
    Account account = accountsByCode.get(code);
    if (account == null) {
      throw new IllegalArgumentException("No account with code " + code);
    }
    return account;
  }
}
