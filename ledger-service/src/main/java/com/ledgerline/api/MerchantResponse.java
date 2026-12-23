package com.ledgerline.api;

import java.time.Instant;
import java.util.UUID;

record MerchantResponse(
    UUID id,
    UUID ledgerId,
    String code,
    String name,
    String currency,
    UUID payableAccountId,
    int feeBps,
    MoneyJson feeFixed,
    UUID createdBy,
    Instant createdAt) {}
