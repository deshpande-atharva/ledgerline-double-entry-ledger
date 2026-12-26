package com.ledgerline.ledger.domain;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import org.junit.jupiter.api.Test;

class PayoutLinesTest {

  private static final AccountId PAYABLE = AccountId.random();
  private static final AccountId IN_TRANSIT = AccountId.random();
  private static final CurrencyCode USD = CurrencyCode.of("USD");

  @Test
  void aPayoutDebitsTheMerchantPayableAndCreditsPayoutsInTransit() {
    assertThat(PayoutLines.payout(PAYABLE, IN_TRANSIT, 1525, USD))
        .containsExactly(
            EntryLine.debit(PAYABLE, Money.of(1525, USD)),
            EntryLine.credit(IN_TRANSIT, Money.of(1525, USD)));
  }

  @Test
  void aReversalMirrorsThePayout() {
    assertThat(PayoutLines.reversal(PAYABLE, IN_TRANSIT, 1525, USD))
        .containsExactly(
            EntryLine.credit(PAYABLE, Money.of(1525, USD)),
            EntryLine.debit(IN_TRANSIT, Money.of(1525, USD)));
  }

  @Test
  void aPayoutAmountMustBePositive() {
    assertThatThrownBy(() -> PayoutLines.payout(PAYABLE, IN_TRANSIT, 0, USD))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> PayoutLines.reversal(PAYABLE, IN_TRANSIT, -1, USD))
        .isInstanceOf(IllegalArgumentException.class);
  }
}
