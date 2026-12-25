package com.ledgerline.ledger.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.assertj.core.groups.Tuple.tuple;

import com.ledgerline.shared.money.CurrencyCode;
import java.util.List;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.constraints.LongRange;
import org.junit.jupiter.api.Test;

class SettlementLinesTest {

  private static final CurrencyCode USD = CurrencyCode.of("USD");
  private static final AccountId RECEIVABLE = AccountId.random();
  private static final AccountId CLEARING = AccountId.random();
  private static final AccountId FEES = AccountId.random();

  private static List<EntryLine> lines(long gross, long fee) {
    return SettlementLines.of(RECEIVABLE, CLEARING, FEES, gross, fee, USD);
  }

  @Test
  void aPositiveNetCreditsTheReceivableAndDebitsClearingAndFees() {
    assertThat(lines(1_000, 30))
        .extracting(EntryLine::accountId, EntryLine::direction, l -> l.amount().amountMinor())
        .containsExactly(
            tuple(RECEIVABLE, Direction.CREDIT, 1_000L),
            tuple(CLEARING, Direction.DEBIT, 970L),
            tuple(FEES, Direction.DEBIT, 30L));
  }

  @Test
  void aZeroNetHasNoClearingLine() {
    assertThat(lines(30, 30))
        .extracting(EntryLine::accountId, EntryLine::direction, l -> l.amount().amountMinor())
        .containsExactly(
            tuple(RECEIVABLE, Direction.CREDIT, 30L), tuple(FEES, Direction.DEBIT, 30L));
  }

  @Test
  void aNegativeNetDebitsTheReceivableAndCreditsClearing() {
    assertThat(lines(-500, 20))
        .extracting(EntryLine::accountId, EntryLine::direction, l -> l.amount().amountMinor())
        .containsExactly(
            tuple(RECEIVABLE, Direction.DEBIT, 500L),
            tuple(CLEARING, Direction.CREDIT, 520L),
            tuple(FEES, Direction.DEBIT, 20L));
  }

  @Test
  void aZeroGrossWithFeesMovesOnlyClearingAndFees() {
    assertThat(lines(0, 10))
        .extracting(EntryLine::accountId, EntryLine::direction, l -> l.amount().amountMinor())
        .containsExactly(tuple(CLEARING, Direction.CREDIT, 10L), tuple(FEES, Direction.DEBIT, 10L));
  }

  @Test
  void aBatchWithoutMovementHasNoLines() {
    assertThat(lines(0, 0)).isEmpty();
  }

  @Test
  void negativeFeesAndOverflowingNetsAreRejected() {
    assertThatThrownBy(() -> lines(100, -1)).isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> lines(Long.MIN_VALUE, 1)).isInstanceOf(ArithmeticException.class);
  }

  @Property(tries = 1000)
  void linesAlwaysBalance(
      @ForAll @LongRange(min = -1_000_000_000_000L, max = 1_000_000_000_000L) long gross,
      @ForAll @LongRange(min = 0, max = 1_000_000_000_000L) long fee) {
    long signed =
        lines(gross, fee).stream()
            .mapToLong(l ->
                l.direction() == Direction.DEBIT
                    ? l.amount().amountMinor()
                    : -l.amount().amountMinor())
            .sum();
    assertThat(signed).isZero();
    assertThat(lines(gross, fee))
        .allSatisfy(l -> assertThat(l.amount().amountMinor()).isPositive());
  }
}
