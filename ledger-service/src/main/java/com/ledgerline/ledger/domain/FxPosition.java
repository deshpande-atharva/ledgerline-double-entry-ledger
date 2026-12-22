package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.Money;
import java.util.Objects;

/** The posted balance of a ledger's FX position account for one currency. */
public record FxPosition(Account account, Money posted) {

  public FxPosition {
    Objects.requireNonNull(account, "account");
    Objects.requireNonNull(posted, "posted");
  }
}
