package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.util.List;

/**
 * The entry lines of a merchant payout of {@code amountMinor}: the merchant payable is debited,
 * since the platform no longer owes the merchant that money, and payouts in transit is credited
 * until the bank confirms the cash left. A canceled or returned payout posts the mirror.
 */
public final class PayoutLines {

  private PayoutLines() {}

  public static List<EntryLine> payout(
      AccountId merchantPayable, AccountId inTransit, long amountMinor, CurrencyCode currency) {
    Money amount = positive(amountMinor, currency);
    return List.of(EntryLine.debit(merchantPayable, amount), EntryLine.credit(inTransit, amount));
  }

  public static List<EntryLine> reversal(
      AccountId merchantPayable, AccountId inTransit, long amountMinor, CurrencyCode currency) {
    Money amount = positive(amountMinor, currency);
    return List.of(EntryLine.credit(merchantPayable, amount), EntryLine.debit(inTransit, amount));
  }

  private static Money positive(long amountMinor, CurrencyCode currency) {
    if (amountMinor <= 0) {
      throw new IllegalArgumentException("a payout amount is positive");
    }
    return Money.of(amountMinor, currency);
  }
}
