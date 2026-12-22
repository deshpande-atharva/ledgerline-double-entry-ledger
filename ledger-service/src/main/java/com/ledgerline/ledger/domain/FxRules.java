package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.Money;
import java.util.List;

/** Validation and leg construction for FX conversions. */
public final class FxRules {

  private FxRules() {}

  /**
   * Checks that the source and target accounts belong to the ledger, are in different currencies,
   * and that the source amount is in the source account's currency.
   */
  public static void validateAccounts(
      LedgerId ledgerId, Account source, Account target, Money sourceAmount) {
    for (Account account : List.of(source, target)) {
      if (!account.ledgerId().equals(ledgerId)) {
        throw new LedgerException(
            LedgerErrorCode.LEDGER_MISMATCH,
            "account " + account.id() + " does not belong to ledger " + ledgerId);
      }
    }
    if (source.currency().equals(target.currency())) {
      throw new LedgerException(
          LedgerErrorCode.FX_SAME_CURRENCY,
          "source and target accounts are both in " + source.currency());
    }
    if (!sourceAmount.currency().equals(source.currency())) {
      throw new LedgerException(
          LedgerErrorCode.CURRENCY_MISMATCH,
          "source amount is in "
              + sourceAmount.currency()
              + " but the source account is in "
              + source.currency());
    }
  }

  /**
   * The four legs, each currency balanced on its own: the source account pays the source amount to
   * the source-currency FX position, and the target-currency FX position pays the target amount to
   * the target account.
   */
  public static List<EntryLine> legs(
      Account source,
      Account sourcePosition,
      Account targetPosition,
      Account target,
      Money sourceAmount,
      Money targetAmount) {
    return List.of(
        EntryLine.debit(source.id(), sourceAmount),
        EntryLine.credit(sourcePosition.id(), sourceAmount),
        EntryLine.debit(targetPosition.id(), targetAmount),
        EntryLine.credit(target.id(), targetAmount));
  }
}
