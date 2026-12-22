package com.ledgerline.api;

import java.util.List;
import java.util.UUID;

record LedgerResponse(
    UUID id, String name, String defaultCurrency, List<AccountResponse> accounts) {}
