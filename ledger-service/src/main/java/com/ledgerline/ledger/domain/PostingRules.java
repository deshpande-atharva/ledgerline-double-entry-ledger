package com.ledgerline.ledger.domain;

import com.ledgerline.shared.money.AmountOverflowException;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.MoneyMath;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;

/** Validation and balance computation for postings. Pure functions over domain values. */
public final class PostingRules {

  private PostingRules() {}

  /**
   * Checks a command against the accounts it references, in this order: entry count, amounts,
   * account existence, ledger membership, currency, per-currency balance.
   *
   * @param accounts the accounts found for the command's account ids; missing ids are absent
   */
  public static void validate(PostingCommand command, Map<AccountId, Account> accounts) {
    List<EntryLine> lines = command.lines();
    if (lines.size() < 2) {
      throw new LedgerException(
          LedgerErrorCode.TOO_FEW_ENTRIES,
          "a transaction needs at least two entries, got " + lines.size());
    }
    for (EntryLine line : lines) {
      if (!line.amount().isPositive()) {
        throw new LedgerException(
            LedgerErrorCode.INVALID_AMOUNT,
            "entry amounts must be positive, got " + line.amount().amountMinor());
      }
    }
    for (EntryLine line : lines) {
      Account account = accounts.get(line.accountId());
      if (account == null) {
        throw new LedgerException(
            LedgerErrorCode.ACCOUNT_NOT_FOUND, "account " + line.accountId() + " does not exist");
      }
      if (!account.ledgerId().equals(command.ledgerId())) {
        throw new LedgerException(
            LedgerErrorCode.LEDGER_MISMATCH,
            "account " + account.id() + " belongs to ledger " + account.ledgerId());
      }
      if (!account.currency().equals(line.amount().currency())) {
        throw new LedgerException(
            LedgerErrorCode.CURRENCY_MISMATCH,
            "account %s is in %s but the entry is in %s"
                .formatted(account.id(), account.currency(), line.amount().currency()));
      }
    }
    Map<CurrencyCode, long[]> totals = new TreeMap<>();
    try {
      for (EntryLine line : lines) {
        long[] debitCredit = totals.computeIfAbsent(line.amount().currency(), c -> new long[2]);
        int side = line.direction() == Direction.DEBIT ? 0 : 1;
        debitCredit[side] = MoneyMath.add(debitCredit[side], line.amount().amountMinor());
      }
    } catch (AmountOverflowException e) {
      throw new LedgerException(LedgerErrorCode.AMOUNT_OVERFLOW, e.getMessage(), e);
    }
    totals.forEach((currency, debitCredit) -> {
      if (debitCredit[0] != debitCredit[1]) {
        throw new LedgerException(
            LedgerErrorCode.UNBALANCED,
            "%s debits %d do not equal credits %d"
                .formatted(currency, debitCredit[0], debitCredit[1]));
      }
    });
  }

  /**
   * Applies a validated command's lines to the current balances of its accounts. Each line gets the
   * next version of its account, so repeated lines on one account get consecutive versions.
   * Accounts that do not allow negative balances are checked after all their lines are applied.
   *
   * @param current the current balance of every account referenced by the command
   */
  public static PostingPlan plan(
      PostingCommand command,
      Map<AccountId, Account> accounts,
      Map<AccountId, AccountBalance> current,
      EntryStatus status) {
    Map<AccountId, AccountBalance> updated = new LinkedHashMap<>();
    List<PostingPlan.PlannedEntry> entries = new ArrayList<>(command.lines().size());
    try {
      for (EntryLine line : command.lines()) {
        AccountBalance before =
            updated.getOrDefault(line.accountId(), current.get(line.accountId()));
        if (before == null) {
          throw new IllegalStateException("No current balance for account " + line.accountId());
        }
        AccountBalance after =
            new AccountBalance(
                line.accountId(),
                before.sums().apply(line.direction(), status, line.amount().amountMinor()),
                MoneyMath.add(before.version(), 1));
        updated.put(line.accountId(), after);
        entries.add(new PostingPlan.PlannedEntry(line, after.version()));
      }
      for (AccountBalance after : updated.values()) {
        Account account = accounts.get(after.accountId());
        if (!account.allowNegative()) {
          long available = after.sums().balances(account.normalBalance()).available();
          if (available < 0) {
            throw new LedgerException(
                LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE,
                "account %s would have available balance %d %s"
                    .formatted(account.id(), available, account.currency()));
          }
        }
      }
    } catch (AmountOverflowException e) {
      throw new LedgerException(LedgerErrorCode.AMOUNT_OVERFLOW, e.getMessage(), e);
    }
    return new PostingPlan(entries, updated);
  }

  /**
   * Applies discarded pending entries to the current balances of their accounts. Each discarded
   * entry increments its account's balance version once, like an appended entry does, so the
   * version keeps counting every change to the balance row; no new entry, and so no entry version,
   * is created. Discarding never lowers an available balance: a discarded pending entry against the
   * account was already subtracted from it, and one in its favour was never added.
   */
  public static Map<AccountId, AccountBalance> planDiscard(
      List<DiscardedEntry> discarded,
      Map<AccountId, Account> accounts,
      Map<AccountId, AccountBalance> current) {
    Map<AccountId, AccountBalance> updated = new LinkedHashMap<>();
    for (DiscardedEntry entry : discarded) {
      AccountBalance before =
          updated.getOrDefault(entry.accountId(), current.get(entry.accountId()));
      if (before == null) {
        throw new IllegalStateException("No current balance for account " + entry.accountId());
      }
      updated.put(
          entry.accountId(),
          new AccountBalance(
              entry.accountId(),
              before.sums().discard(entry.direction(), entry.amountMinor()),
              MoneyMath.add(before.version(), 1)));
    }
    for (AccountBalance after : updated.values()) {
      Account account = accounts.get(after.accountId());
      NormalBalance side = account.normalBalance();
      long availableBefore = current.get(after.accountId()).sums().balances(side).available();
      long availableAfter = after.sums().balances(side).available();
      if (availableAfter < availableBefore) {
        throw new IllegalStateException(
            "Discard lowered the available balance of account " + account.id());
      }
    }
    return updated;
  }

  /**
   * Checks the kind-specific fields of a command posted directly: only standard and adjustment
   * transactions may be posted this way, an adjustment needs a reason, and only an adjustment may
   * carry a reason or reference the transaction it corrects.
   */
  public static void validateDirectPosting(PostingCommand command) {
    if (!command.kind().directlyPostable()) {
      throw new LedgerException(
          LedgerErrorCode.TRANSACTION_KIND_NOT_ALLOWED,
          command.kind() + " transactions are created by their own operation");
    }
    if (command.kind() == TransactionKind.ADJUSTMENT) {
      if (command.reason() == null || command.reason().isBlank()) {
        throw new LedgerException(
            LedgerErrorCode.ADJUSTMENT_REASON_REQUIRED, "an adjustment requires a reason");
      }
    } else if (command.reason() != null || command.adjustsTransactionId() != null) {
      throw new LedgerException(
          LedgerErrorCode.INVALID_TRANSACTION_LINK,
          "only an adjustment may carry a reason or reference an adjusted transaction");
    }
  }

  /** Rejects effective times further ahead of {@code now} than {@code tolerance}. */
  public static void requireNotInFuture(Instant effectiveAt, Instant now, Duration tolerance) {
    if (effectiveAt.isAfter(now.plus(tolerance))) {
      throw new LedgerException(
          LedgerErrorCode.EFFECTIVE_AT_IN_FUTURE,
          "effectiveAt %s is more than %s in the future".formatted(effectiveAt, tolerance));
    }
  }
}
