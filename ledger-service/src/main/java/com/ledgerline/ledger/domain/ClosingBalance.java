package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.CurrencyCode;
import java.util.Objects;

/** Cumulative posted sums of an account over entries effective before a closed period's end. */
public record ClosingBalance(
    AccountId accountId, CurrencyCode currency, long postedDebits, long postedCredits) {

  public ClosingBalance {
    Objects.requireNonNull(accountId, "accountId");
    Objects.requireNonNull(currency, "currency");
  }
}
