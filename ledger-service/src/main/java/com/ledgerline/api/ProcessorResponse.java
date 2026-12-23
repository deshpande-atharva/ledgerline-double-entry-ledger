package com.ledgerline.api;

import java.time.Instant;
import java.util.UUID;

record ProcessorResponse(
    UUID id,
    UUID ledgerId,
    String code,
    String baseUrl,
    String currency,
    UUID receivableAccountId,
    int priority,
    boolean enabled,
    UUID createdBy,
    Instant createdAt) {}
