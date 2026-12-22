package com.ledgerline.ledger.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.util.List;
import java.util.Map;
import org.assertj.core.api.ThrowableAssert.ThrowingCallable;
import org.junit.jupiter.api.Test;

class PostingRulesTest {

  private static final CurrencyCode USD = CurrencyCode.of("USD");
  private static final CurrencyCode EUR = CurrencyCode.of("EUR");
  private static final LedgerId LEDGER = LedgerId.random();

  private final Account cash = account("CASH", NormalBalance.DEBIT, USD, true);
  private final Account wallet = account("WALLET", NormalBalance.CREDIT, USD, false);
  private final Account eurCash = account("CASH_EUR", NormalBalance.DEBIT, EUR, true);
  private final Account eurWallet = account("WALLET_EUR", NormalBalance.CREDIT, EUR, true);
  private final Map<AccountId, Account> accounts =
      Map.of(
          cash.id(), cash, wallet.id(), wallet, eurCash.id(), eurCash, eurWallet.id(), eurWallet);

  @Test
  void acceptsBalancedMultiCurrencyTransaction() {
    PostingRules.validate(
        command(
            EntryLine.debit(cash.id(), usd(100)),
            EntryLine.credit(wallet.id(), usd(100)),
            EntryLine.debit(eurCash.id(), eur(7)),
            EntryLine.credit(eurWallet.id(), eur(7))),
        accounts);
  }

  @Test
  void rejectsFewerThanTwoEntries() {
    assertRejected(
        () -> PostingRules.validate(command(EntryLine.debit(cash.id(), usd(1))), accounts),
        LedgerErrorCode.TOO_FEW_ENTRIES);
  }

  @Test
  void rejectsNonPositiveAmounts() {
    assertRejected(
        () ->
            PostingRules.validate(
                command(EntryLine.debit(cash.id(), usd(0)), EntryLine.credit(wallet.id(), usd(0))),
                accounts),
        LedgerErrorCode.INVALID_AMOUNT);
    assertRejected(
        () ->
            PostingRules.validate(
                command(
                    EntryLine.debit(cash.id(), usd(-5)), EntryLine.credit(wallet.id(), usd(-5))),
                accounts),
        LedgerErrorCode.INVALID_AMOUNT);
  }

  @Test
  void rejectsUnknownAccount() {
    assertRejected(
        () ->
            PostingRules.validate(
                command(
                    EntryLine.debit(AccountId.random(), usd(1)),
                    EntryLine.credit(wallet.id(), usd(1))),
                accounts),
        LedgerErrorCode.ACCOUNT_NOT_FOUND);
  }

  @Test
  void rejectsAccountFromAnotherLedger() {
    Account foreign =
        new Account(
            AccountId.random(),
            LedgerId.random(),
            "FOREIGN",
            "Foreign",
            AccountType.ASSET,
            NormalBalance.DEBIT,
            USD,
            true);

    assertRejected(
        () ->
            PostingRules.validate(
                command(
                    EntryLine.debit(foreign.id(), usd(1)), EntryLine.credit(wallet.id(), usd(1))),
                Map.of(foreign.id(), foreign, wallet.id(), wallet)),
        LedgerErrorCode.LEDGER_MISMATCH);
  }

  @Test
  void rejectsEntryCurrencyDifferentFromAccountCurrency() {
    assertRejected(
        () ->
            PostingRules.validate(
                command(
                    EntryLine.debit(cash.id(), eur(1)), EntryLine.credit(eurWallet.id(), eur(1))),
                accounts),
        LedgerErrorCode.CURRENCY_MISMATCH);
  }

  @Test
  void rejectsUnbalancedTransactionsPerCurrency() {
    assertRejected(
        () ->
            PostingRules.validate(
                command(
                    EntryLine.debit(cash.id(), usd(100)), EntryLine.credit(wallet.id(), usd(99))),
                accounts),
        LedgerErrorCode.UNBALANCED);
    assertRejected(
        () ->
            PostingRules.validate(
                command(
                    EntryLine.debit(cash.id(), usd(100)),
                    EntryLine.credit(eurWallet.id(), eur(100))),
                accounts),
        LedgerErrorCode.UNBALANCED);
  }

  @Test
  void rejectsOverflowingTotals() {
    assertRejected(
        () ->
            PostingRules.validate(
                command(
                    EntryLine.debit(cash.id(), usd(Long.MAX_VALUE)),
                    EntryLine.debit(cash.id(), usd(1)),
                    EntryLine.credit(wallet.id(), usd(Long.MAX_VALUE))),
                accounts),
        LedgerErrorCode.AMOUNT_OVERFLOW);
  }

  @Test
  void planAssignsConsecutiveVersionsToRepeatedAccountsAndAggregatesSums() {
    PostingCommand command =
        command(
            EntryLine.debit(cash.id(), usd(30)),
            EntryLine.credit(wallet.id(), usd(50)),
            EntryLine.debit(cash.id(), usd(20)));
    Map<AccountId, AccountBalance> current =
        Map.of(
            cash.id(), new AccountBalance(cash.id(), BalanceSums.ZERO, 4),
            wallet.id(), new AccountBalance(wallet.id(), BalanceSums.ZERO, 0));

    PostingPlan plan = PostingRules.plan(command, accounts, current, EntryStatus.POSTED);

    assertThat(plan.entries())
        .extracting(PostingPlan.PlannedEntry::accountVersion)
        .containsExactly(5L, 1L, 6L);
    assertThat(plan.newBalances().get(cash.id()))
        .isEqualTo(new AccountBalance(cash.id(), new BalanceSums(50, 0, 0, 0), 6));
    assertThat(plan.newBalances().get(wallet.id()))
        .isEqualTo(new AccountBalance(wallet.id(), new BalanceSums(0, 50, 0, 0), 1));
  }

  @Test
  void planRejectsNegativeAvailableOnNoNegativeAccount() {
    PostingCommand spend =
        command(EntryLine.debit(wallet.id(), usd(101)), EntryLine.credit(cash.id(), usd(101)));
    Map<AccountId, AccountBalance> current =
        Map.of(
            wallet.id(), new AccountBalance(wallet.id(), new BalanceSums(0, 100, 0, 0), 1),
            cash.id(), new AccountBalance(cash.id(), new BalanceSums(100, 0, 0, 0), 1));

    assertRejected(
        () -> PostingRules.plan(spend, accounts, current, EntryStatus.POSTED),
        LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
  }

  @Test
  void planAllowsSpendingExactlyTheAvailableBalanceAndNegativeOnAllowedAccounts() {
    PostingCommand spend =
        command(EntryLine.debit(wallet.id(), usd(100)), EntryLine.credit(cash.id(), usd(100)));
    Map<AccountId, AccountBalance> current =
        Map.of(
            wallet.id(), new AccountBalance(wallet.id(), new BalanceSums(0, 100, 0, 0), 1),
            cash.id(), new AccountBalance(cash.id(), BalanceSums.ZERO, 0));

    PostingPlan plan = PostingRules.plan(spend, accounts, current, EntryStatus.POSTED);

    assertThat(
            plan.newBalances().get(wallet.id()).sums().balances(NormalBalance.CREDIT).available())
        .isZero();
    assertThat(plan.newBalances().get(cash.id()).sums().balances(NormalBalance.DEBIT).posted())
        .isEqualTo(-100);
  }

  @Test
  void planRejectsOverflowOfMaterializedSums() {
    PostingCommand command =
        command(EntryLine.debit(cash.id(), usd(1)), EntryLine.credit(wallet.id(), usd(1)));
    Map<AccountId, AccountBalance> current =
        Map.of(
            cash.id(), new AccountBalance(cash.id(), new BalanceSums(Long.MAX_VALUE, 0, 0, 0), 1),
            wallet.id(), new AccountBalance(wallet.id(), BalanceSums.ZERO, 0));

    assertRejected(
        () -> PostingRules.plan(command, accounts, current, EntryStatus.POSTED),
        LedgerErrorCode.AMOUNT_OVERFLOW);
  }

  private static void assertRejected(ThrowingCallable call, LedgerErrorCode code) {
    assertThatThrownBy(call)
        .isInstanceOfSatisfying(LedgerException.class, e -> assertThat(e.code()).isEqualTo(code));
  }

  private static PostingCommand command(EntryLine... lines) {
    return new PostingCommand(LEDGER, "test", null, List.of(lines));
  }

  private static Account account(
      String code, NormalBalance normal, CurrencyCode currency, boolean allowNegative) {
    return new Account(
        AccountId.random(),
        LEDGER,
        code,
        code,
        normal == NormalBalance.DEBIT ? AccountType.ASSET : AccountType.LIABILITY,
        normal,
        currency,
        allowNegative);
  }

  private static Money usd(long minor) {
    return Money.of(minor, USD);
  }

  private static Money eur(long minor) {
    return Money.of(minor, EUR);
  }
}
