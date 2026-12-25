package com.ledgerline.api;

import java.util.List;
import java.util.UUID;

record SettlementBatchListResponse(
    UUID ledgerId, List<SettlementBatchResponse> batches, String nextCursor) {}
