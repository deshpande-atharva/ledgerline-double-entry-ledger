package com.ledgerline.webhooks.domain;

import java.time.Instant;
import java.util.UUID;

/**
 * A delivery failed without another request because its last attempt was sent but never recorded
 * and its attempt cycle was used up. Whether the receiver got that request is unknown.
 */
public record UnrecordedDelivery(UUID deliveryId, UUID endpointId, Instant failedAt) {}
