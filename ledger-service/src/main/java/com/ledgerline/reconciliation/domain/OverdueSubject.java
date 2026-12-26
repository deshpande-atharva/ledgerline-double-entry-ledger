package com.ledgerline.reconciliation.domain;

import java.time.Instant;
import java.util.UUID;

/** A settlement batch or payout still waiting for its bank statement line since an instant. */
public record OverdueSubject(String subjectType, UUID subjectId, String currency, Instant since) {}
