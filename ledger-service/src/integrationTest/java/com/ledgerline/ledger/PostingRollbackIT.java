package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyCollection;
import static org.mockito.ArgumentMatchers.anyList;
import static org.mockito.ArgumentMatchers.anyMap;
import static org.mockito.Mockito.doThrow;
import static org.mockito.Mockito.reset;
import static org.mockito.Mockito.verify;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.persistence.AccountBalanceRepository;
import com.ledgerline.ledger.persistence.EntryRepository;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.util.List;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.test.context.bean.override.mockito.MockitoSpyBean;

/**
 * A failure after the transaction and its entries have been inserted, but before balances are
 * written, must leave no trace. The failure is injected through spied repositories.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class PostingRollbackIT extends SpringIntegrationTest {

  private static final CurrencyCode USD = CurrencyCode.of("USD");

  @MockitoSpyBean AccountBalanceRepository balanceRepository;
  @MockitoSpyBean EntryRepository entryRepository;
  @Autowired PostingService posting;
  @Autowired BalanceService balances;
  @Autowired LedgerSetupService setup;
  @Autowired JdbcClient jdbc;

  @AfterEach
  void resetSpies() {
    reset(balanceRepository, entryRepository);
  }

  @Test
  void failureBetweenEntryInsertAndBalanceUpdateRollsBackEverything() {
    LedgerChart chart = setup.createLedger("rollback-it", USD);
    LedgerStateProbe probe = new LedgerStateProbe(jdbc);
    LedgerStateProbe.State before = probe.capture(chart.ledger().id());
    doThrow(new IllegalStateException("injected failure"))
        .when(balanceRepository)
        .updateAll(anyCollection(), anyMap());
    PostingCommand command =
        new PostingCommand(
            chart.ledger().id(),
            "will fail",
            null,
            List.of(
                EntryLine.debit(
                    chart.account(ChartOfAccountsTemplate.BANK_CASH).id(), Money.of(100, USD)),
                EntryLine.credit(
                    chart.account(ChartOfAccountsTemplate.CUSTOMER_WALLETS).id(),
                    Money.of(100, USD))));

    assertThatThrownBy(() -> posting.post(TestPrincipals.SYSTEM, command))
        .hasMessage("injected failure");

    verify(entryRepository).insertAll(any(), any(), any(), any(), anyList());
    assertThat(probe.capture(chart.ledger().id())).isEqualTo(before);
    assertThat(before.transactions()).isZero();
    assertThat(balances.balanceDrift(chart.ledger().id())).isEmpty();

    reset(balanceRepository);
    posting.post(TestPrincipals.SYSTEM, command);
    assertThat(probe.capture(chart.ledger().id()).transactions()).isEqualTo(1);
  }
}
