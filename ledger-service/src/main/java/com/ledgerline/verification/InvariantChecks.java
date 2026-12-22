package com.ledgerline.verification;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountState;
import com.ledgerline.ledger.domain.BalanceSums;
import com.ledgerline.ledger.domain.EntryTotals;
import com.ledgerline.shared.money.CurrencyCode;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;

/**
 * Compares independently read ledger data. The inputs must come from one snapshot: balance rows and
 * entry totals read at different moments disagree whenever a posting commits in between.
 */
final class InvariantChecks {

  private InvariantChecks() {}

  static List<Violation> trialBalance(String check, Map<CurrencyCode, Long> netByCurrency) {
    List<Violation> violations = new ArrayList<>();
    netByCurrency.forEach((currency, net) -> {
      if (net != 0) {
        violations.add(
            new Violation(
                "INV-06", check, Map.of("currency", currency.value(), "net", Long.toString(net))));
      }
    });
    return violations;
  }

  static List<Violation> materializedBalances(List<AccountState> states, List<EntryTotals> totals) {
    Map<AccountId, EntryTotals> byAccount = new HashMap<>();
    totals.forEach(t -> byAccount.put(t.accountId(), t));
    List<Violation> violations = new ArrayList<>();
    for (AccountState state : states) {
      EntryTotals fromEntries = byAccount.remove(state.accountId());
      BalanceSums expectedSums = fromEntries == null ? BalanceSums.ZERO : fromEntries.sums();
      long expectedVersion = fromEntries == null ? 0 : fromEntries.expectedVersion();
      long maxVersion = fromEntries == null ? 0 : fromEntries.maxVersion();
      if (!state.sums().equals(expectedSums)
          || state.version() != expectedVersion
          || state.version() < maxVersion) {
        violations.add(
            new Violation(
                "INV-03",
                "materialized_balance",
                Map.of(
                    "accountId", state.accountId().toString(),
                    "materialized", describe(state.sums()) + " version=" + state.version(),
                    "fromEntries",
                        describe(expectedSums)
                            + " expectedVersion="
                            + expectedVersion
                            + " maxVersion="
                            + maxVersion)));
      }
    }
    byAccount.forEach((accountId, orphan) ->
        violations.add(
            new Violation(
                "INV-03",
                "entries_without_balance_row",
                Map.of("accountId", accountId.toString()))));
    return violations;
  }

  static List<Violation> noNegativeAvailable(List<AccountState> states) {
    List<Violation> violations = new ArrayList<>();
    for (AccountState state : states) {
      if (state.allowNegative()) {
        continue;
      }
      long available = state.sums().balances(state.normalBalance()).available();
      if (available < 0) {
        violations.add(
            new Violation(
                "INV-04",
                "no_negative_available",
                Map.of(
                    "accountId", state.accountId().toString(),
                    "available", Long.toString(available),
                    "currency", state.currency().value())));
      }
    }
    return violations;
  }

  private static String describe(BalanceSums s) {
    return "PD=%d PC=%d pd=%d pc=%d"
        .formatted(s.postedDebits(), s.postedCredits(), s.pendingDebits(), s.pendingCredits());
  }
}
