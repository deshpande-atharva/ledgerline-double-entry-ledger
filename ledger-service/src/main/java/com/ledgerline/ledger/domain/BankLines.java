package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.util.List;

/**
 * The entry lines that recognize a matched bank statement line of signed {@code amountMinor}
 * (credits to the bank account positive). Bank cash moves by exactly the line's amount, in its
 * direction; the counter account takes the other side. A positive deposit debits bank cash and
 * credits settlement clearing; a negative one (a processor debit for a net-negative batch) posts
 * the mirror. A payout debit and a bank fee debit both credit bank cash.
 */
public final class BankLines {

  private BankLines() {}

  public static List<EntryLine> deposit(
      AccountId bankCash, AccountId settlementClearing, long amountMinor, CurrencyCode currency) {
    return cashAgainst(bankCash, settlementClearing, amountMinor, currency);
  }

  public static List<EntryLine> payoutCleared(
      AccountId bankCash, AccountId inTransit, long amountMinor, CurrencyCode currency) {
    requireDebit(amountMinor);
    return cashAgainst(bankCash, inTransit, amountMinor, currency);
  }

  public static List<EntryLine> fee(
      AccountId bankCash, AccountId feeExpense, long amountMinor, CurrencyCode currency) {
    requireDebit(amountMinor);
    return cashAgainst(bankCash, feeExpense, amountMinor, currency);
  }

  private static List<EntryLine> cashAgainst(
      AccountId bankCash, AccountId counter, long amountMinor, CurrencyCode currency) {
    if (amountMinor == 0) {
      throw new IllegalArgumentException("a bank statement line moves a non-zero amount");
    }
    Money amount = Money.of(Math.absExact(amountMinor), currency);
    return amountMinor > 0
        ? List.of(EntryLine.debit(bankCash, amount), EntryLine.credit(counter, amount))
        : List.of(EntryLine.credit(bankCash, amount), EntryLine.debit(counter, amount));
  }

  private static void requireDebit(long amountMinor) {
    if (amountMinor >= 0) {
      throw new IllegalArgumentException("a payout or fee line debits the bank account");
    }
  }
}
