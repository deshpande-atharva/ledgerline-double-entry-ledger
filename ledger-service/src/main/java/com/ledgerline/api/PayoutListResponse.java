package com.ledgerline.api;

import java.util.List;
import java.util.UUID;

record PayoutListResponse(UUID ledgerId, List<PayoutResponse> payouts, String nextCursor) {}
