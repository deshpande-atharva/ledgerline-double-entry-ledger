package com.ledgerline.api;

import java.time.Instant;
import java.util.UUID;

record ProcessorIntegrationResponse(
    UUID id,
    String code,
    String baseUrl,
    String callbackSecretRef,
    boolean enabled,
    UUID createdBy,
    Instant createdAt) {}
