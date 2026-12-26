package com.ledgerline.payouts.domain;

import com.ledgerline.shared.money.CurrencyCode;
import java.util.UUID;

/** A merchant as the payouts module sees it, read through the payments module's view. */
public record PayoutMerchant(
    UUID merchantId, UUID ledgerId, String code, CurrencyCode currency, UUID payableAccountId) {}
