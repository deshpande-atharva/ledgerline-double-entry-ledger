package com.ledgerline.api;

import java.time.Instant;
import java.util.List;
import java.util.UUID;

record IntegrationReviewItemsResponse(String integrationCode, List<Item> items) {

  /** A callback of the integration that matches no payment and needs review. */
  record Item(String check, String severity, String reason, UUID callbackId, Instant receivedAt) {}
}
