package com.ledgerline.api;

import java.util.List;
import java.util.UUID;

record TrialBalanceResponse(UUID ledgerId, boolean balanced, List<CurrencyNet> currencies) {

  record CurrencyNet(String currency, MoneyJson postedDebitsMinusCredits) {}
}
