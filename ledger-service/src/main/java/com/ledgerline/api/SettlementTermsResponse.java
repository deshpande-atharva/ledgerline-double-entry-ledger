package com.ledgerline.api;

record SettlementTermsResponse(
    String integration,
    String currency,
    String calendar,
    String cutoffLocalTime,
    int settlementLagBusinessDays) {}
