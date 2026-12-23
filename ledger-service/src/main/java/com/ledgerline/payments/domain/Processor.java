package com.ledgerline.payments.domain;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PrincipalId;
import com.ledgerline.shared.money.CurrencyCode;
import java.time.Instant;

/**
 * A card processor for one currency of a ledger. Routing tries enabled processors in ascending
 * {@code priority} (0 first).
 */
public record Processor(
    ProcessorId id,
    LedgerId ledgerId,
    String code,
    String baseUrl,
    CurrencyCode currency,
    AccountId receivableAccountId,
    int priority,
    boolean enabled,
    PrincipalId createdBy,
    Instant createdAt) {}
