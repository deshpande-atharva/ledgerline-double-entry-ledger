package com.ledgerline.api;

import java.time.Instant;
import java.util.UUID;

record SettlementItemResponse(
    UUID id,
    String kind,
    UUID paymentId,
    UUID refundId,
    UUID sourceTransactionId,
    MoneyJson gross,
    MoneyJson processorFee,
    MoneyJson net,
    Instant recordedAt,
    boolean late) {}
