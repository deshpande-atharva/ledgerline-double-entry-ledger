package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.CurrencyCode;

/** An account's materialized balance row together with the attributes needed to interpret it. */
public record AccountState(
    AccountId accountId,
    NormalBalance normalBalance,
    boolean allowNegative,
    CurrencyCode currency,
    BalanceSums sums,
    long version) {}
