package com.ledgerline.api;

import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.NormalBalance;
import java.util.UUID;

record AccountResponse(
    UUID id,
    UUID ledgerId,
    String code,
    String name,
    AccountType type,
    NormalBalance normalBalance,
    String currency,
    boolean allowNegative) {

  static AccountResponse of(Account a) {
    return new AccountResponse(
        a.id().value(),
        a.ledgerId().value(),
        a.code(),
        a.name(),
        a.type(),
        a.normalBalance(),
        a.currency().value(),
        a.allowNegative());
  }
}
