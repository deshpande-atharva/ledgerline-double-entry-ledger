package com.ledgerline.verification;

import com.ledgerline.ledger.domain.LedgerId;
import java.time.Instant;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.List;
import java.util.Map;

/**
 * Chooses the ledgers of one scheduled verification tick: never-verified ledgers first, newest
 * first among them, then the ledgers whose last verification is oldest. Verifying a ledger moves it
 * behind every other ledger, so for a fixed set of {@code n} ledgers and {@code perTick} ledgers a
 * tick, every ledger is verified within {@code ceil(n / perTick)} ticks.
 */
final class FairVerificationOrder {

  private FairVerificationOrder() {}

  /**
   * @param ledgers every ledger, in creation order
   * @param lastVerified the time each ledger was last verified or attempted; absent if never
   */
  static List<LedgerId> next(
      List<LedgerId> ledgers, Map<LedgerId, Instant> lastVerified, int perTick) {
    if (perTick < 1) {
      throw new IllegalArgumentException("at least one ledger is verified per tick");
    }
    List<Ranked> ranked = new ArrayList<>(ledgers.size());
    for (int i = 0; i < ledgers.size(); i++) {
      ranked.add(new Ranked(ledgers.get(i), lastVerified.get(ledgers.get(i)), i));
    }
    ranked.sort(
        Comparator.comparing(Ranked::verified, Comparator.nullsFirst(Comparator.naturalOrder()))
            .thenComparing(r -> r.verified() == null ? -r.created() : r.created()));
    return ranked.stream().limit(perTick).map(Ranked::ledger).toList();
  }

  private record Ranked(LedgerId ledger, Instant verified, int created) {}
}
