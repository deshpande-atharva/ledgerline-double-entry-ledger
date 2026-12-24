package com.ledgerline.payments.domain;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;
import java.util.UUID;

/**
 * A card processor for one currency of a ledger: a ledger's use of a {@link ProcessorIntegration},
 * whose code and base URL it carries. Routing tries enabled processors of enabled integrations in
 * ascending {@code priority} (0 first).
 */
public record Processor(
    ProcessorId id,
    LedgerId ledgerId,
    String code,
    UUID integrationId,
    String baseUrl,
    CurrencyCode currency,
    AccountId receivableAccountId,
    int priority,
    boolean enabled,
    PrincipalId createdBy,
    Instant createdAt) {}
