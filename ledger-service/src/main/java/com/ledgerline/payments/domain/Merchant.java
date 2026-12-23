package com.ledgerline.payments.domain;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;

/** A merchant: its payable account and fee schedule (basis points plus a fixed amount). */
public record Merchant(
    MerchantId id,
    LedgerId ledgerId,
    String code,
    String name,
    CurrencyCode currency,
    AccountId payableAccountId,
    int feeBps,
    long feeFixedMinor,
    PrincipalId createdBy,
    Instant createdAt) {}
