package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.util.ArrayList;
import java.util.List;

/**
 * The entry lines that settle a batch with signed gross {@code G} and non-negative processor fee
 * {@code F}, where the net {@code N = G - F} reaches settlement clearing.
 *
 * <p>The processor receivable carried {@code G} as a debit balance since capture (refunds reduced
 * it), so settlement credits it by {@code G}; clearing is debited by what the processor pays,
 * {@code N}; the fee withheld is debited to fee expense. Every line is oriented by the sign of its
 * amount: a negative gross debits the receivable by {@code -G} and a negative net credits clearing
 * by {@code -N}. Since {@code -G + N + F = 0} for every sign combination, the lines balance; a zero
 * amount has no line, and a batch with no movement has no lines at all.
 */
public final class SettlementLines {

  private SettlementLines() {}

  public static List<EntryLine> of(
      AccountId receivable,
      AccountId clearing,
      AccountId feeExpense,
      long grossMinor,
      long feeMinor,
      CurrencyCode currency) {
    if (feeMinor < 0) {
      throw new IllegalArgumentException("a processor fee is never negative");
    }
    long netMinor = Math.subtractExact(grossMinor, feeMinor);
    List<EntryLine> lines = new ArrayList<>(3);
    if (grossMinor > 0) {
      lines.add(EntryLine.credit(receivable, Money.of(grossMinor, currency)));
    } else if (grossMinor < 0) {
      lines.add(EntryLine.debit(receivable, Money.of(Math.negateExact(grossMinor), currency)));
    }
    if (netMinor > 0) {
      lines.add(EntryLine.debit(clearing, Money.of(netMinor, currency)));
    } else if (netMinor < 0) {
      lines.add(EntryLine.credit(clearing, Money.of(Math.negateExact(netMinor), currency)));
    }
    if (feeMinor > 0) {
      lines.add(EntryLine.debit(feeExpense, Money.of(feeMinor, currency)));
    }
    return List.copyOf(lines);
  }
}
