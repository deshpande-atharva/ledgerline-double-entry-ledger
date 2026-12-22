package com.ledgerline.ledger.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.shared.money.AmountOverflowException;
import org.junit.jupiter.api.Test;

class BalanceSumsTest {

  private static final BalanceSums SUMS = new BalanceSums(100, 1_000, 30, 7);

  @Test
  void creditNormalFormulas() {
    Balances b = SUMS.balances(NormalBalance.CREDIT);

    assertThat(b.posted()).isEqualTo(1_000 - 100);
    assertThat(b.pending()).isEqualTo((1_000 + 7) - (100 + 30));
    assertThat(b.available()).isEqualTo(1_000 - (100 + 30));
  }

  @Test
  void debitNormalFormulas() {
    Balances b = SUMS.balances(NormalBalance.DEBIT);

    assertThat(b.posted()).isEqualTo(100 - 1_000);
    assertThat(b.pending()).isEqualTo((100 + 30) - (1_000 + 7));
    assertThat(b.available()).isEqualTo(100 - (1_000 + 7));
  }

  @Test
  void pendingAgainstTheAccountReducesAvailableButPendingInItsFavourDoesNot() {
    BalanceSums wallet = new BalanceSums(0, 500, 0, 0);

    assertThat(
            wallet.apply(Direction.DEBIT, EntryStatus.PENDING, 200).balances(NormalBalance.CREDIT))
        .isEqualTo(new Balances(500, 300, 300));
    assertThat(
            wallet.apply(Direction.CREDIT, EntryStatus.PENDING, 200).balances(NormalBalance.CREDIT))
        .isEqualTo(new Balances(500, 700, 500));
  }

  @Test
  void applyAddsToTheMatchingSum() {
    assertThat(BalanceSums.ZERO.apply(Direction.DEBIT, EntryStatus.POSTED, 5))
        .isEqualTo(new BalanceSums(5, 0, 0, 0));
    assertThat(BalanceSums.ZERO.apply(Direction.CREDIT, EntryStatus.POSTED, 5))
        .isEqualTo(new BalanceSums(0, 5, 0, 0));
    assertThat(BalanceSums.ZERO.apply(Direction.DEBIT, EntryStatus.PENDING, 5))
        .isEqualTo(new BalanceSums(0, 0, 5, 0));
    assertThat(BalanceSums.ZERO.apply(Direction.CREDIT, EntryStatus.PENDING, 5))
        .isEqualTo(new BalanceSums(0, 0, 0, 5));
  }

  @Test
  void applyRejectsNonPositiveAmountsAndDiscardedStatus() {
    assertThatThrownBy(() -> BalanceSums.ZERO.apply(Direction.DEBIT, EntryStatus.POSTED, 0))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> BalanceSums.ZERO.apply(Direction.DEBIT, EntryStatus.DISCARDED, 1))
        .isInstanceOf(IllegalArgumentException.class);
  }

  @Test
  void overflowInSumsOrFormulasRaisesDomainError() {
    BalanceSums nearMax = new BalanceSums(Long.MAX_VALUE, 0, 0, 0);

    assertThatThrownBy(() -> nearMax.apply(Direction.DEBIT, EntryStatus.POSTED, 1))
        .isInstanceOf(AmountOverflowException.class);
    assertThatThrownBy(() ->
            new BalanceSums(0, Long.MAX_VALUE, 0, Long.MAX_VALUE).balances(NormalBalance.CREDIT))
        .isInstanceOf(AmountOverflowException.class);
  }

  @Test
  void sumsMustNotBeNegative() {
    assertThatThrownBy(() -> new BalanceSums(-1, 0, 0, 0))
        .isInstanceOf(IllegalArgumentException.class);
  }
}
