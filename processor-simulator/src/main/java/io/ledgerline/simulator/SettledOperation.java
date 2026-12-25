package io.ledgerline.simulator;

import java.time.Instant;

/**
 * A capture or refund the simulator applied, as its own books record it: the idempotency key the
 * merchant sent, the authorization it applied to, the reference the simulator issued, the amount
 * and currency, and when it was applied.
 */
public record SettledOperation(
    Operation operation,
    String merchantReference,
    String authorizationReference,
    String processorReference,
    long amountMinor,
    String currency,
    Instant appliedAt) {}
