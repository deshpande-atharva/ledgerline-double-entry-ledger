package io.ledgerline.simulator;

/**
 * An authorization as the simulated processor holds it.
 *
 * @param idempotencyKey the key of the request that created it
 * @param reference the processor reference returned for it
 * @param state AUTHORIZED, CAPTURED, CANCELED or VOIDED
 * @param amountMinor the authorized amount
 * @param capturedMinor the captured amount, 0 until captured
 * @param refundedMinor the total refunded
 * @param currency ISO 4217 code
 */
public record AuthorizationState(
    String idempotencyKey,
    String reference,
    String state,
    long amountMinor,
    long capturedMinor,
    long refundedMinor,
    String currency) {}
