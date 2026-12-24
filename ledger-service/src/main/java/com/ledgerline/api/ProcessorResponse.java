package com.ledgerline.api;

import java.time.Instant;
import java.util.UUID;

record ProcessorResponse(
    UUID id,
    UUID ledgerId,
    String code,
    UUID integrationId,
    String baseUrl,
    String currency,
    UUID receivableAccountId,
    int priority,
    boolean enabled,
    UUID createdBy,
    Instant createdAt) {}
