package com.ledgerline.payments.domain;

import com.ledgerline.ledger.domain.PrincipalId;
import java.time.Instant;
import java.util.UUID;

/**
 * An external processor endpoint shared by every ledger that routes to it. The code is unique
 * across the system; {@code callbackSecretRef} names the configuration key that holds the callback
 * signing secret, never the secret itself. A disabled integration takes no new payments but still
 * answers inquiries and has its callbacks accepted, so payments already sent to it can finish.
 */
public record ProcessorIntegration(
    UUID id,
    String code,
    String baseUrl,
    String callbackSecretRef,
    boolean enabled,
    PrincipalId createdBy,
    Instant createdAt) {}
