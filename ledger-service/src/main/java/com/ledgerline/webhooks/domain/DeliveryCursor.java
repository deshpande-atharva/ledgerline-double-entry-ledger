package com.ledgerline.webhooks.domain;

import java.time.Instant;
import java.util.UUID;

/**
 * A position in a delivery listing: deliveries after this one in (created, id) descending order.
 */
public record DeliveryCursor(Instant createdAt, UUID id) {}
