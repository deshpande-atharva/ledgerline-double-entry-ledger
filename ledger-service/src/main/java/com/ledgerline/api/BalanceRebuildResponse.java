package com.ledgerline.api;

import com.ledgerline.ledger.domain.BalanceDifference;
import com.ledgerline.ledger.domain.BalanceRebuild;
import com.ledgerline.ledger.domain.BalanceSums;
import java.time.Instant;
import java.util.List;
import java.util.UUID;

record BalanceRebuildResponse(
    UUID id,
    UUID ledgerId,
    BalanceRebuild.Mode mode,
    UUID requestedBy,
    Instant startedAt,
    Instant finishedAt,
    long accountsChecked,
    int repairedAccounts,
    List<Difference> differences) {

  record Difference(UUID accountId, Sums materialized, Sums rebuilt) {}

  record Sums(
      long postedDebits,
      long postedCredits,
      long pendingDebits,
      long pendingCredits,
      long version) {

    static Sums of(BalanceSums sums, long version) {
      return new Sums(
          sums.postedDebits(),
          sums.postedCredits(),
          sums.pendingDebits(),
          sums.pendingCredits(),
          version);
    }
  }

  static BalanceRebuildResponse of(BalanceRebuild rebuild) {
    return new BalanceRebuildResponse(
        rebuild.id(),
        rebuild.ledgerId().value(),
        rebuild.mode(),
        rebuild.requestedBy().value(),
        rebuild.startedAt(),
        rebuild.finishedAt(),
        rebuild.accountsChecked(),
        rebuild.repairedAccounts(),
        rebuild.differences().stream().map(BalanceRebuildResponse::difference).toList());
  }

  private static Difference difference(BalanceDifference d) {
    return new Difference(
        d.accountId().value(),
        Sums.of(d.materialized(), d.materializedVersion()),
        Sums.of(d.rebuilt(), d.rebuiltVersion()));
  }
}
