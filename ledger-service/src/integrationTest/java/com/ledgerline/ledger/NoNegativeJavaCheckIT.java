package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.catchThrowableOfType;
import static org.mockito.ArgumentMatchers.any;
import static org.mockito.ArgumentMatchers.anyCollection;
import static org.mockito.ArgumentMatchers.anyList;
import static org.mockito.ArgumentMatchers.anyMap;
import static org.mockito.Mockito.never;
import static org.mockito.Mockito.reset;
import static org.mockito.Mockito.verify;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.persistence.AccountBalanceRepository;
import com.ledgerline.ledger.persistence.EntryRepository;
import com.ledgerline.ledger.persistence.TransactionRepository;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.sql.SQLException;
import java.util.List;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.dao.DataAccessException;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.test.context.bean.override.mockito.MockitoSpyBean;

/**
 * The application-level no-negative check rejects an overdraw after locking but before any write,
 * so the database backstop is never reached and no constraint error is raised.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class NoNegativeJavaCheckIT extends SpringIntegrationTest {

  private static final CurrencyCode USD = CurrencyCode.of("USD");

  @MockitoSpyBean TransactionRepository transactionRepository;
  @MockitoSpyBean EntryRepository entryRepository;
  @MockitoSpyBean AccountBalanceRepository balanceRepository;
  @Autowired PostingService posting;
  @Autowired BalanceService balances;
  @Autowired LedgerSetupService setup;
  @Autowired JdbcClient jdbc;

  @AfterEach
  void resetSpies() {
    reset(transactionRepository, entryRepository, balanceRepository);
  }

  @Test
  void overdrawIsRejectedByTheDomainBeforeAnyWrite() {
    LedgerChart chart = setup.createLedger("java-check-it", USD);
    AccountId cash = chart.account(ChartOfAccountsTemplate.BANK_CASH).id();
    AccountId wallet = chart.account(ChartOfAccountsTemplate.CUSTOMER_WALLETS).id();
    posting.post(
        TestPrincipals.SYSTEM,
        new PostingCommand(
            chart.ledger().id(),
            "fund",
            null,
            List.of(
                EntryLine.debit(cash, Money.of(100, USD)),
                EntryLine.credit(wallet, Money.of(100, USD)))));
    LedgerStateProbe probe = new LedgerStateProbe(jdbc);
    LedgerStateProbe.State before = probe.capture(chart.ledger().id());
    reset(transactionRepository, entryRepository, balanceRepository);

    LedgerException rejected =
        catchThrowableOfType(
            LedgerException.class,
            () ->
                posting.post(
                    TestPrincipals.SYSTEM,
                    new PostingCommand(
                        chart.ledger().id(),
                        "overdraw",
                        null,
                        List.of(
                            EntryLine.debit(wallet, Money.of(101, USD)),
                            EntryLine.credit(cash, Money.of(101, USD))))));

    assertThat(rejected.code()).isEqualTo(LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
    for (Throwable cause = rejected; cause != null; cause = cause.getCause()) {
      assertThat(cause).isNotInstanceOfAny(SQLException.class, DataAccessException.class);
    }
    verify(balanceRepository).lockForUpdate(anyCollection());
    verify(transactionRepository, never())
        .insert(any(), any(), any(), any(), any(), any(), any(), any());
    verify(entryRepository, never()).insertAll(any(), any(), any(), any(), anyList());
    verify(balanceRepository, never()).updateAll(anyCollection(), anyMap());
    assertThat(probe.capture(chart.ledger().id())).isEqualTo(before);
    assertThat(balances.current(wallet).available().amountMinor()).isEqualTo(100);
  }
}
