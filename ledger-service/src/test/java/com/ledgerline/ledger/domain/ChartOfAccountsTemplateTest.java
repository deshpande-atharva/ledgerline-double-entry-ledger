package com.ledgerline.ledger.domain;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.shared.money.CurrencyCode;
import java.util.List;
import org.junit.jupiter.api.Test;

class ChartOfAccountsTemplateTest {

  private static final CurrencyCode EUR = CurrencyCode.of("EUR");

  @Test
  void coversRequiredAccountsWithExpectedTypesAndSides() {
    List<AccountSpec> chart = ChartOfAccountsTemplate.accountsFor(EUR);

    assertThat(chart)
        .extracting(
            AccountSpec::code, AccountSpec::type, AccountSpec::normalBalance, AccountSpec::currency)
        .containsExactlyInAnyOrder(
            tuple("BANK_CASH", AccountType.ASSET, NormalBalance.DEBIT),
            tuple("PROCESSOR_RECEIVABLE", AccountType.ASSET, NormalBalance.DEBIT),
            tuple("SETTLEMENT_CLEARING", AccountType.ASSET, NormalBalance.DEBIT),
            tuple("MERCHANT_PAYABLE", AccountType.LIABILITY, NormalBalance.CREDIT),
            tuple("CUSTOMER_WALLETS", AccountType.LIABILITY, NormalBalance.CREDIT),
            tuple("FEE_REVENUE", AccountType.REVENUE, NormalBalance.CREDIT),
            tuple("FX_POSITION_EUR", AccountType.ASSET, NormalBalance.DEBIT),
            tuple("SUSPENSE", AccountType.LIABILITY, NormalBalance.CREDIT),
            tuple("WRITE_OFF_EXPENSE", AccountType.EXPENSE, NormalBalance.DEBIT),
            tuple("PROCESSOR_FEE_EXPENSE", AccountType.EXPENSE, NormalBalance.DEBIT),
            tuple("PAYOUTS_IN_TRANSIT", AccountType.LIABILITY, NormalBalance.CREDIT),
            tuple("BANK_FEE_EXPENSE", AccountType.EXPENSE, NormalBalance.DEBIT));
  }

  @Test
  void systemAccountsCarryTheirSystemRoles() {
    assertThat(ChartOfAccountsTemplate.accountsFor(EUR))
        .filteredOn(spec -> spec.systemRole() != null)
        .extracting(AccountSpec::code, AccountSpec::systemRole)
        .containsExactlyInAnyOrder(
            org.assertj.core.groups.Tuple.tuple("FX_POSITION_EUR", SystemRole.FX_POSITION),
            org.assertj.core.groups.Tuple.tuple("FEE_REVENUE", SystemRole.FEE_REVENUE),
            org.assertj.core.groups.Tuple.tuple(
                "SETTLEMENT_CLEARING", SystemRole.SETTLEMENT_CLEARING),
            org.assertj.core.groups.Tuple.tuple(
                "PROCESSOR_FEE_EXPENSE", SystemRole.PROCESSOR_FEE_EXPENSE),
            org.assertj.core.groups.Tuple.tuple(
                "PAYOUTS_IN_TRANSIT", SystemRole.PAYOUTS_IN_TRANSIT),
            org.assertj.core.groups.Tuple.tuple("BANK_CASH", SystemRole.BANK_CASH),
            org.assertj.core.groups.Tuple.tuple("BANK_FEE_EXPENSE", SystemRole.BANK_FEE_EXPENSE));
  }

  @Test
  void onlyCustomerWalletsAndPayoutsInTransitForbidNegativeBalances() {
    assertThat(ChartOfAccountsTemplate.accountsFor(EUR))
        .filteredOn(spec -> !spec.allowNegative())
        .extracting(AccountSpec::code)
        .containsExactlyInAnyOrder(
            ChartOfAccountsTemplate.CUSTOMER_WALLETS, ChartOfAccountsTemplate.PAYOUTS_IN_TRANSIT);
  }

  private static org.assertj.core.groups.Tuple tuple(
      String code, AccountType type, NormalBalance side) {
    return org.assertj.core.groups.Tuple.tuple(code, type, side, EUR);
  }
}
