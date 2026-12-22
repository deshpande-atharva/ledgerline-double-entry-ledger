package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.MoneyMath;

/**
 * Materialized per-account sums. Posted sums cover posted entries; pending sums cover entries that
 * are still pending only, so they are not cumulative with the posted sums.
 */
public record BalanceSums(
    long postedDebits, long postedCredits, long pendingDebits, long pendingCredits) {

  public static final BalanceSums ZERO = new BalanceSums(0, 0, 0, 0);

  public BalanceSums {
    if (postedDebits < 0 || postedCredits < 0 || pendingDebits < 0 || pendingCredits < 0) {
      throw new IllegalArgumentException("Balance sums must not be negative");
    }
  }

  public BalanceSums apply(Direction direction, EntryStatus status, long amountMinor) {
    if (amountMinor <= 0) {
      throw new IllegalArgumentException("Entry amount must be positive: " + amountMinor);
    }
    return switch (status) {
      case POSTED ->
          direction == Direction.DEBIT
              ? new BalanceSums(
                  MoneyMath.add(postedDebits, amountMinor),
                  postedCredits,
                  pendingDebits,
                  pendingCredits)
              : new BalanceSums(
                  postedDebits,
                  MoneyMath.add(postedCredits, amountMinor),
                  pendingDebits,
                  pendingCredits);
      case PENDING ->
          direction == Direction.DEBIT
              ? new BalanceSums(
                  postedDebits,
                  postedCredits,
                  MoneyMath.add(pendingDebits, amountMinor),
                  pendingCredits)
              : new BalanceSums(
                  postedDebits,
                  postedCredits,
                  pendingDebits,
                  MoneyMath.add(pendingCredits, amountMinor));
      case DISCARDED -> throw new IllegalArgumentException("Discarded entries do not change sums");
    };
  }

  /**
   * Removes a discarded pending entry from the pending sums. Posted sums are unchanged: discarding
   * never alters posted history.
   */
  public BalanceSums discard(Direction direction, long amountMinor) {
    if (amountMinor <= 0) {
      throw new IllegalArgumentException("Entry amount must be positive: " + amountMinor);
    }
    long debits = direction == Direction.DEBIT ? amountMinor : 0;
    long credits = direction == Direction.CREDIT ? amountMinor : 0;
    if (debits > pendingDebits || credits > pendingCredits) {
      throw new IllegalStateException(
          "Discarding %s %d exceeds pending sums pd=%d pc=%d"
              .formatted(direction, amountMinor, pendingDebits, pendingCredits));
    }
    return new BalanceSums(
        postedDebits,
        postedCredits,
        MoneyMath.subtract(pendingDebits, debits),
        MoneyMath.subtract(pendingCredits, credits));
  }

  /**
   * Derives posted, pending and available balances, signed so that a positive value is on the
   * account's normal side.
   *
   * <pre>
   * credit-normal: posted = PC - PD; pending = (PC + pc) - (PD + pd); available = PC - (PD + pd)
   * debit-normal:  posted = PD - PC; pending = (PD + pd) - (PC + pc); available = PD - (PC + pc)
   * </pre>
   *
   * Available balance excludes pending entries in the account's favour and includes those against
   * it, so a hold reduces what can be spent before it posts.
   */
  public Balances balances(NormalBalance normalBalance) {
    long normalPosted = normalBalance == NormalBalance.CREDIT ? postedCredits : postedDebits;
    long oppositePosted = normalBalance == NormalBalance.CREDIT ? postedDebits : postedCredits;
    long normalPending = normalBalance == NormalBalance.CREDIT ? pendingCredits : pendingDebits;
    long oppositePending = normalBalance == NormalBalance.CREDIT ? pendingDebits : pendingCredits;

    long oppositeTotal = MoneyMath.add(oppositePosted, oppositePending);
    return new Balances(
        MoneyMath.subtract(normalPosted, oppositePosted),
        MoneyMath.subtract(MoneyMath.add(normalPosted, normalPending), oppositeTotal),
        MoneyMath.subtract(normalPosted, oppositeTotal));
  }
}
