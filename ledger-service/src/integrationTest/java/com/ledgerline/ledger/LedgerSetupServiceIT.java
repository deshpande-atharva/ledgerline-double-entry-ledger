package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountSpec;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.BalanceSnapshot;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.persistence.AccountRepository;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import org.assertj.core.api.ThrowableAssert.ThrowingCallable;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;

@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class LedgerSetupServiceIT extends SpringIntegrationTest {

  private static final CurrencyCode GBP = CurrencyCode.of("GBP");

  @Autowired LedgerSetupService setup;
  @Autowired BalanceService balances;
  @Autowired AccountRepository accounts;
  @Autowired JdbcClient jdbc;

  @Test
  void createsLedgerWithTemplateChartAndZeroBalanceRows() {
    LedgerChart chart = setup.createLedger("setup-it", GBP);

    assertThat(accounts.findByLedger(chart.ledger().id()))
        .containsExactlyInAnyOrderElementsOf(chart.accountsByCode().values())
        .hasSize(ChartOfAccountsTemplate.accountsFor(GBP).size())
        .allSatisfy(a -> assertThat(a.currency()).isEqualTo(GBP));
    for (Account account : chart.accountsByCode().values()) {
      Money zero = Money.zero(GBP);
      assertThat(balances.current(account.id()))
          .isEqualTo(new BalanceSnapshot(account.id(), zero, zero, zero, 0));
    }
    assertThat(chart.account(ChartOfAccountsTemplate.CUSTOMER_WALLETS).allowNegative()).isFalse();
    assertThat(chart.account("FX_POSITION_GBP").type()).isEqualTo(AccountType.ASSET);
  }

  @Test
  void openingAnAccountWithATakenCodeIsRejectedAndRolledBack() {
    LedgerChart chart = setup.createLedger("dup", GBP);
    AccountSpec duplicate =
        new AccountSpec(
            ChartOfAccountsTemplate.SUSPENSE,
            "dup",
            AccountType.LIABILITY,
            NormalBalance.CREDIT,
            GBP,
            true);

    assertRejected(
        () -> setup.openAccount(chart.ledger().id(), duplicate),
        LedgerErrorCode.DUPLICATE_ACCOUNT_CODE);
    assertThat(accounts.findByLedger(chart.ledger().id())).hasSize(chart.accountsByCode().size());
  }

  @Test
  void unsupportedCurrencyAndUnknownLedgerAreRejected() {
    assertRejected(
        () -> setup.createLedger("xts", CurrencyCode.of("XTS")),
        LedgerErrorCode.UNSUPPORTED_CURRENCY);
    assertRejected(
        () ->
            setup.openAccount(
                LedgerId.random(),
                new AccountSpec("A", "a", AccountType.ASSET, NormalBalance.DEBIT, GBP, true)),
        LedgerErrorCode.LEDGER_NOT_FOUND);
  }

  @Test
  void everyAccountHasExactlyOneBalanceRow() {
    LedgerChart chart = setup.createLedger("rows", GBP);

    assertThat(
            jdbc.sql(
                    "SELECT count(*) FROM ledger.accounts a"
                        + " LEFT JOIN ledger.account_balances b ON b.account_id = a.id"
                        + " WHERE a.ledger_id = :id AND b.account_id IS NULL")
                .param("id", chart.ledger().id().value())
                .query(Long.class)
                .single())
        .isZero();
  }

  private static void assertRejected(ThrowingCallable call, LedgerErrorCode code) {
    assertThatThrownBy(call)
        .isInstanceOfSatisfying(LedgerException.class, e -> assertThat(e.code()).isEqualTo(code));
  }
}
