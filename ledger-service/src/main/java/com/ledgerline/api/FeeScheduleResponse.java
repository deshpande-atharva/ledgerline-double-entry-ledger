package com.ledgerline.api;

record FeeScheduleResponse(
    String integration, String currency, int feeBps, MoneyJson feeFixed, String refundFeePolicy) {}
