package com.ledgerline.verification;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountState;
import com.ledgerline.ledger.domain.BalanceSums;
import com.ledgerline.ledger.domain.EntryTotals;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.shared.money.CurrencyCode;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import org.junit.jupiter.api.Test;

class InvariantChecksTest {

  private static final CurrencyCode USD = CurrencyCode.of("USD");

  private static AccountState state(
      AccountId id, NormalBalance normal, boolean allowNegative, BalanceSums sums, long version) {
    return new AccountState(id, normal, allowNegative, USD, sums, version);
  }

  @Test
  void trialBalanceReportsEveryNonZeroCurrency() {
    Map<CurrencyCode, Long> net = new LinkedHashMap<>();
    net.put(USD, 0L);
    net.put(CurrencyCode.of("EUR"), 5L);
    net.put(CurrencyCode.of("JPY"), -3L);

    List<Violation> violations = InvariantChecks.trialBalance("posted_trial_balance", net);

    assertThat(violations)
        .extracting(v -> v.detail().get("currency"))
        .containsExactly("EUR", "JPY");
    assertThat(violations)
        .allSatisfy(v -> {
          assertThat(v.invariant()).isEqualTo("INV-06");
          assertThat(v.check()).isEqualTo("posted_trial_balance");
        });
  }

  @Test
  void matchingBalancesPass() {
    AccountId id = AccountId.random();
    BalanceSums sums = new BalanceSums(10, 3, 2, 1);

    assertThat(
            InvariantChecks.materializedBalances(
                List.of(state(id, NormalBalance.DEBIT, true, sums, 4)),
                List.of(new EntryTotals(id, sums, 4, 0, 4))))
        .isEmpty();
  }

  @Test
  void discardedEntriesAdvanceTheExpectedVersion() {
    AccountId discarded = AccountId.random();
    AccountId missingDiscardStep = AccountId.random();
    BalanceSums sums = new BalanceSums(10, 0, 0, 0);

    List<Violation> violations =
        InvariantChecks.materializedBalances(
            List.of(
                state(discarded, NormalBalance.DEBIT, true, sums, 3),
                state(missingDiscardStep, NormalBalance.DEBIT, true, sums, 2)),
            List.of(
                new EntryTotals(discarded, sums, 2, 1, 2),
                new EntryTotals(missingDiscardStep, sums, 2, 1, 2)));

    assertThat(violations)
        .extracting(v -> v.detail().get("accountId"))
        .containsExactly(missingDiscardStep.toString());
  }

  @Test
  void untouchedAccountWithoutEntriesPasses() {
    AccountId id = AccountId.random();

    assertThat(
            InvariantChecks.materializedBalances(
                List.of(state(id, NormalBalance.DEBIT, true, BalanceSums.ZERO, 0)), List.of()))
        .isEmpty();
  }

  @Test
  void differingSumsVersionOrVersionGapsAreReported() {
    AccountId sumsDiffer = AccountId.random();
    AccountId versionDiffers = AccountId.random();
    AccountId versionGap = AccountId.random();
    AccountId noEntries = AccountId.random();
    BalanceSums sums = new BalanceSums(10, 0, 0, 0);

    List<Violation> violations =
        InvariantChecks.materializedBalances(
            List.of(
                state(sumsDiffer, NormalBalance.DEBIT, true, new BalanceSums(11, 0, 0, 0), 1),
                state(versionDiffers, NormalBalance.DEBIT, true, sums, 2),
                state(versionGap, NormalBalance.DEBIT, true, sums, 2),
                state(noEntries, NormalBalance.DEBIT, true, sums, 1)),
            List.of(
                new EntryTotals(sumsDiffer, sums, 1, 0, 1),
                new EntryTotals(versionDiffers, sums, 1, 0, 1),
                new EntryTotals(versionGap, sums, 2, 0, 3)));

    assertThat(violations)
        .extracting(v -> v.detail().get("accountId"))
        .containsExactly(
            sumsDiffer.toString(),
            versionDiffers.toString(),
            versionGap.toString(),
            noEntries.toString());
    assertThat(violations).allSatisfy(v -> assertThat(v.invariant()).isEqualTo("INV-03"));
  }

  @Test
  void entriesForAnAccountWithoutABalanceRowAreReported() {
    AccountId orphan = AccountId.random();

    List<Violation> violations =
        InvariantChecks.materializedBalances(
            List.of(), List.of(new EntryTotals(orphan, new BalanceSums(1, 0, 0, 0), 1, 0, 1)));

    assertThat(violations)
        .singleElement()
        .satisfies(v -> {
          assertThat(v.check()).isEqualTo("entries_without_balance_row");
          assertThat(v.detail()).containsEntry("accountId", orphan.toString());
        });
  }

  @Test
  void negativeAvailableIsReportedOnlyForNoNegativeAccounts() {
    AccountId wallet = AccountId.random();
    AccountId cash = AccountId.random();
    AccountId funded = AccountId.random();
    BalanceSums overdrawnCredit = new BalanceSums(0, 10, 11, 0);

    List<Violation> violations =
        InvariantChecks.noNegativeAvailable(
            List.of(
                state(wallet, NormalBalance.CREDIT, false, overdrawnCredit, 2),
                state(cash, NormalBalance.DEBIT, true, new BalanceSums(0, 5, 0, 0), 1),
                state(funded, NormalBalance.CREDIT, false, new BalanceSums(0, 10, 10, 0), 2)));

    assertThat(violations)
        .singleElement()
        .satisfies(v -> {
          assertThat(v.invariant()).isEqualTo("INV-04");
          assertThat(v.detail())
              .containsEntry("accountId", wallet.toString())
              .containsEntry("available", "-1")
              .containsEntry("currency", "USD");
        });
  }
}
