package com.ledgerline.api;

import java.util.List;
import java.util.UUID;

record WebhookDeliveryListResponse(
    UUID merchantId, List<WebhookDeliveryResponse> deliveries, String nextCursor) {}
