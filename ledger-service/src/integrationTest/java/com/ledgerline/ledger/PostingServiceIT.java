package com.ledgerline.ledger;

import static com.ledgerline.ledger.domain.ChartOfAccountsTemplate.BANK_CASH;
import static com.ledgerline.ledger.domain.ChartOfAccountsTemplate.CUSTOMER_WALLETS;
import static com.ledgerline.ledger.domain.ChartOfAccountsTemplate.FEE_REVENUE;
import static com.ledgerline.ledger.domain.ChartOfAccountsTemplate.MERCHANT_PAYABLE;
import static com.ledgerline.ledger.domain.ChartOfAccountsTemplate.PROCESSOR_RECEIVABLE;
import static com.ledgerline.ledger.domain.ChartOfAccountsTemplate.SETTLEMENT_CLEARING;
import static com.ledgerline.ledger.domain.ChartOfAccountsTemplate.SUSPENSE;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PeriodService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountSpec;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.BalanceSnapshot;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.ledger.persistence.CurrencyRepository;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.CurrencyUnit;
import com.ledgerline.shared.money.Money;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.assertj.core.api.ThrowableAssert.ThrowingCallable;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;

@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class PostingServiceIT extends SpringIntegrationTest {

  private static final CurrencyCode USD = CurrencyCode.of("USD");

  @Autowired PostingService posting;
  @Autowired PeriodService periods;
  @Autowired BalanceService balances;
  @Autowired LedgerSetupService setup;
  @Autowired CurrencyRepository currencies;
  @Autowired JdbcClient jdbc;

  private LedgerChart chart;
  private LedgerStateProbe probe;

  @BeforeEach
  void createLedger() {
    chart = setup.createLedger("posting-it", USD);
    probe = new LedgerStateProbe(jdbc);
  }

  @Test
  void cardCaptureWithFeePostsEntriesAndUpdatesBalances() {
    PostingResult result =
        posting.post(
            TestPrincipals.SYSTEM,
            command(
                "card capture",
                EntryLine.debit(id(PROCESSOR_RECEIVABLE), usd(10_000)),
                EntryLine.credit(id(MERCHANT_PAYABLE), usd(9_710)),
                EntryLine.credit(id(FEE_REVENUE), usd(290))));

    assertThat(result.bookingSeq()).isPositive();
    assertThat(result.balances())
        .containsEntry(id(PROCESSOR_RECEIVABLE), snapshot(PROCESSOR_RECEIVABLE, 10_000, 1))
        .containsEntry(id(MERCHANT_PAYABLE), snapshot(MERCHANT_PAYABLE, 9_710, 1))
        .containsEntry(id(FEE_REVENUE), snapshot(FEE_REVENUE, 290, 1));
    assertThat(balances.current(id(MERCHANT_PAYABLE)))
        .isEqualTo(snapshot(MERCHANT_PAYABLE, 9_710, 1));
    assertThat(balances.trialBalance(chart.ledger().id())).containsExactly(Map.entry(USD, 0L));
    assertThat(balances.balanceDrift(chart.ledger().id())).isEmpty();
    assertThat(
            jdbc.sql(
                    "SELECT count(*) FROM ledger.entries WHERE transaction_id = :id"
                        + " AND status = 'POSTED' AND effective_at = :at")
                .param("id", result.transactionId().value())
                .param("at", result.effectiveAt().atOffset(java.time.ZoneOffset.UTC))
                .query(Long.class)
                .single())
        .isEqualTo(3);
  }

  @Test
  void documentedMoneyFlowsProduceDocumentedBalances() {
    posting.post(
        TestPrincipals.SYSTEM,
        command(
            "card capture",
            EntryLine.debit(id(PROCESSOR_RECEIVABLE), usd(10_000)),
            EntryLine.credit(id(MERCHANT_PAYABLE), usd(9_710)),
            EntryLine.credit(id(FEE_REVENUE), usd(290))));
    posting.post(
        TestPrincipals.SYSTEM,
        command(
            "settlement",
            EntryLine.debit(id(SETTLEMENT_CLEARING), usd(10_000)),
            EntryLine.credit(id(PROCESSOR_RECEIVABLE), usd(10_000))));
    posting.post(
        TestPrincipals.SYSTEM,
        command(
            "processor payout received",
            EntryLine.debit(id(BANK_CASH), usd(10_000)),
            EntryLine.credit(id(SETTLEMENT_CLEARING), usd(10_000))));
    posting.post(
        TestPrincipals.SYSTEM,
        command(
            "merchant payout",
            EntryLine.debit(id(MERCHANT_PAYABLE), usd(9_710)),
            EntryLine.credit(id(BANK_CASH), usd(9_710))));
    posting.post(TestPrincipals.SYSTEM, fund(5_000));
    posting.post(
        TestPrincipals.SYSTEM,
        command(
            "wallet spend",
            EntryLine.debit(id(CUSTOMER_WALLETS), usd(2_000)),
            EntryLine.credit(id(MERCHANT_PAYABLE), usd(2_000))));
    posting.post(
        TestPrincipals.SYSTEM,
        command(
            "unidentified credit",
            EntryLine.debit(id(BANK_CASH), usd(700)),
            EntryLine.credit(id(SUSPENSE), usd(700))));

    Map<String, Long> expected =
        Map.of(
            BANK_CASH, 5_990L,
            PROCESSOR_RECEIVABLE, 0L,
            SETTLEMENT_CLEARING, 0L,
            MERCHANT_PAYABLE, 2_000L,
            CUSTOMER_WALLETS, 3_000L,
            FEE_REVENUE, 290L,
            SUSPENSE, 700L);
    expected.forEach((code, amount) ->
        assertThat(balances.current(id(code)).posted()).as(code).isEqualTo(usd(amount)));
    assertThat(balances.trialBalance(chart.ledger().id())).containsExactly(Map.entry(USD, 0L));
    assertThat(balances.balanceDrift(chart.ledger().id())).isEmpty();
    assertRejected(
        () ->
            posting.post(
                TestPrincipals.SYSTEM,
                command(
                    "overspend",
                    EntryLine.debit(id(CUSTOMER_WALLETS), usd(3_001)),
                    EntryLine.credit(id(MERCHANT_PAYABLE), usd(3_001)))),
        LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
  }

  @Test
  void bookingSequenceIncreasesWithBookingOrder() {
    long first = posting.post(TestPrincipals.SYSTEM, fund(100)).bookingSeq();
    long second = posting.post(TestPrincipals.SYSTEM, fund(100)).bookingSeq();

    assertThat(second).isGreaterThan(first);
  }

  @Test
  void repeatedAccountInOneTransactionGetsConsecutiveVersions() {
    PostingResult result =
        posting.post(
            TestPrincipals.SYSTEM,
            command(
                "split",
                EntryLine.debit(id(BANK_CASH), usd(30)),
                EntryLine.debit(id(BANK_CASH), usd(70)),
                EntryLine.credit(id(CUSTOMER_WALLETS), usd(100))));

    assertThat(result.balances().get(id(BANK_CASH)).version()).isEqualTo(2);
    assertThat(
            jdbc.sql(
                    "SELECT account_version FROM ledger.entries WHERE transaction_id = :id"
                        + " AND account_id = :account ORDER BY account_version")
                .param("id", result.transactionId().value())
                .param("account", id(BANK_CASH).value())
                .query(Long.class)
                .list())
        .containsExactly(1L, 2L);
    assertThat(balances.asOfVersion(id(BANK_CASH), 1).posted()).isEqualTo(usd(30));
    assertThat(balances.asOfVersion(id(BANK_CASH), 2).posted()).isEqualTo(usd(100));
  }

  @Test
  void historicalBalancesByVersionAndByEffectiveTimeDiffer() {
    periods.open(
        chart.ledger().id(),
        Instant.parse("2020-01-01T00:00:00Z"),
        Instant.parse("2020-02-01T00:00:00Z"));
    Instant monday = Instant.parse("2020-01-13T09:00:00Z");
    Instant tuesday = Instant.parse("2020-01-14T09:00:00Z");
    Instant wednesday = Instant.parse("2020-01-15T09:00:00Z");
    posting.post(TestPrincipals.SYSTEM, fundAt(500, wednesday));
    posting.post(TestPrincipals.SYSTEM, fundAt(200, monday));

    assertThat(balances.asOfVersion(id(CUSTOMER_WALLETS), 0).posted()).isEqualTo(usd(0));
    assertThat(balances.asOfVersion(id(CUSTOMER_WALLETS), 1).posted()).isEqualTo(usd(500));
    assertThat(balances.asOfVersion(id(CUSTOMER_WALLETS), 2).posted()).isEqualTo(usd(700));
    assertThat(balances.asOfEffective(id(CUSTOMER_WALLETS), monday.minusSeconds(1)).posted())
        .isEqualTo(usd(0));
    assertThat(balances.asOfEffective(id(CUSTOMER_WALLETS), tuesday).posted()).isEqualTo(usd(200));
    assertThat(balances.asOfEffective(id(CUSTOMER_WALLETS), wednesday).posted())
        .isEqualTo(usd(700));
  }

  @Test
  void walletCannotBeOverdrawnAndRejectionLeavesNoTrace() {
    posting.post(TestPrincipals.SYSTEM, fund(100));
    LedgerStateProbe.State before = probe.capture(chart.ledger().id());

    assertRejected(
        () ->
            posting.post(
                TestPrincipals.SYSTEM,
                command(
                    "overdraw",
                    EntryLine.debit(id(CUSTOMER_WALLETS), usd(101)),
                    EntryLine.credit(id(MERCHANT_PAYABLE), usd(101)))),
        LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
    assertThat(probe.capture(chart.ledger().id())).isEqualTo(before);
  }

  @Test
  void walletCanBeSpentToExactlyZero() {
    posting.post(TestPrincipals.SYSTEM, fund(100));

    posting.post(
        TestPrincipals.SYSTEM,
        command(
            "spend all",
            EntryLine.debit(id(CUSTOMER_WALLETS), usd(100)),
            EntryLine.credit(id(MERCHANT_PAYABLE), usd(100))));

    assertThat(balances.current(id(CUSTOMER_WALLETS)).available()).isEqualTo(usd(0));
  }

  @Test
  void rejectedCommandsReportTheViolatedRuleAndChangeNothing() {
    posting.post(TestPrincipals.SYSTEM, fund(100));
    LedgerChart other = setup.createLedger("other", USD);
    Account eurAccount =
        setup.openAccount(
            chart.ledger().id(),
            new AccountSpec(
                "EUR_CASH",
                "EUR cash",
                AccountType.ASSET,
                NormalBalance.DEBIT,
                CurrencyCode.of("EUR"),
                true));
    LedgerStateProbe.State before = probe.capture(chart.ledger().id());

    assertRejected(
        () ->
            posting.post(
                TestPrincipals.SYSTEM,
                new PostingCommand(
                    LedgerId.random(),
                    "x",
                    null,
                    List.of(
                        EntryLine.debit(id(BANK_CASH), usd(1)),
                        EntryLine.credit(id(SUSPENSE), usd(1))))),
        LedgerErrorCode.LEDGER_NOT_FOUND);
    assertRejected(
        () ->
            posting.post(
                TestPrincipals.SYSTEM, command("x", EntryLine.debit(id(BANK_CASH), usd(1)))),
        LedgerErrorCode.TOO_FEW_ENTRIES);
    assertRejected(
        () ->
            posting.post(
                TestPrincipals.SYSTEM,
                command(
                    "x",
                    EntryLine.debit(id(BANK_CASH), usd(0)),
                    EntryLine.credit(id(SUSPENSE), usd(0)))),
        LedgerErrorCode.INVALID_AMOUNT);
    assertRejected(
        () ->
            posting.post(
                TestPrincipals.SYSTEM,
                command(
                    "x",
                    EntryLine.debit(AccountId.of(UUID.randomUUID()), usd(1)),
                    EntryLine.credit(id(SUSPENSE), usd(1)))),
        LedgerErrorCode.ACCOUNT_NOT_FOUND);
    assertRejected(
        () ->
            posting.post(
                TestPrincipals.SYSTEM,
                command(
                    "x",
                    EntryLine.debit(other.account(BANK_CASH).id(), usd(1)),
                    EntryLine.credit(id(SUSPENSE), usd(1)))),
        LedgerErrorCode.LEDGER_MISMATCH);
    assertRejected(
        () ->
            posting.post(
                TestPrincipals.SYSTEM,
                command(
                    "x",
                    EntryLine.debit(eurAccount.id(), usd(1)),
                    EntryLine.credit(id(SUSPENSE), usd(1)))),
        LedgerErrorCode.CURRENCY_MISMATCH);
    assertRejected(
        () ->
            posting.post(
                TestPrincipals.SYSTEM,
                command(
                    "x",
                    EntryLine.debit(id(BANK_CASH), usd(2)),
                    EntryLine.credit(id(SUSPENSE), usd(1)))),
        LedgerErrorCode.UNBALANCED);
    assertRejected(
        () ->
            posting.post(
                TestPrincipals.SYSTEM,
                command(
                    "x",
                    EntryLine.debit(id(BANK_CASH), usd(Long.MAX_VALUE)),
                    EntryLine.debit(id(BANK_CASH), usd(1)),
                    EntryLine.credit(id(SUSPENSE), usd(Long.MAX_VALUE)))),
        LedgerErrorCode.AMOUNT_OVERFLOW);

    assertThat(probe.capture(chart.ledger().id())).isEqualTo(before);
  }

  @Test
  void materializedSumsNearLongMaxOverflowIsRejected() {
    posting.post(
        TestPrincipals.SYSTEM,
        command(
            "max",
            EntryLine.debit(id(BANK_CASH), usd(Long.MAX_VALUE)),
            EntryLine.credit(id(SUSPENSE), usd(Long.MAX_VALUE))));
    LedgerStateProbe.State before = probe.capture(chart.ledger().id());

    assertRejected(
        () ->
            posting.post(
                TestPrincipals.SYSTEM,
                command(
                    "one more",
                    EntryLine.debit(id(BANK_CASH), usd(1)),
                    EntryLine.credit(id(SUSPENSE), usd(1)))),
        LedgerErrorCode.AMOUNT_OVERFLOW);
    assertThat(probe.capture(chart.ledger().id())).isEqualTo(before);
    assertThat(balances.current(id(BANK_CASH)).posted()).isEqualTo(usd(Long.MAX_VALUE));
  }

  @Test
  void amountsAreStoredInMinorUnitsOfEachCurrencyExponent() {
    for (String code : List.of("JPY", "KWD", "USD")) {
      CurrencyCode currency = CurrencyCode.of(code);
      CurrencyUnit unit = currencies.find(currency).orElseThrow();
      LedgerChart ledger = setup.createLedger("exponent " + code, currency);
      Money amount =
          unit.parse(code.equals("JPY") ? "1500" : code.equals("KWD") ? "1.005" : "12.34");

      posting.post(
          TestPrincipals.SYSTEM,
          new PostingCommand(
              ledger.ledger().id(),
              "fund",
              null,
              List.of(
                  EntryLine.debit(ledger.account(BANK_CASH).id(), amount),
                  EntryLine.credit(ledger.account(CUSTOMER_WALLETS).id(), amount))));

      BalanceSnapshot wallet = balances.current(ledger.account(CUSTOMER_WALLETS).id());
      assertThat(unit.format(wallet.posted()))
          .isEqualTo(code.equals("JPY") ? "1500" : code.equals("KWD") ? "1.005" : "12.34");
    }
    assertThat(currencies.find(CurrencyCode.of("JPY")).orElseThrow().minorUnitExponent()).isZero();
    assertThat(currencies.find(CurrencyCode.of("KWD")).orElseThrow().minorUnitExponent())
        .isEqualTo(3);
    assertThat(currencies.find(CurrencyCode.of("XXX"))).isEmpty();
  }

  private PostingCommand fund(long amount) {
    return fundAt(amount, null);
  }

  private PostingCommand fundAt(long amount, Instant effectiveAt) {
    return new PostingCommand(
        chart.ledger().id(),
        "wallet top-up",
        effectiveAt,
        List.of(
            EntryLine.debit(id(BANK_CASH), usd(amount)),
            EntryLine.credit(id(CUSTOMER_WALLETS), usd(amount))));
  }

  private PostingCommand command(String description, EntryLine... lines) {
    return new PostingCommand(chart.ledger().id(), description, null, List.of(lines));
  }

  private AccountId id(String code) {
    return chart.account(code).id();
  }

  private BalanceSnapshot snapshot(String code, long amount, long version) {
    return new BalanceSnapshot(id(code), usd(amount), usd(amount), usd(amount), version);
  }

  private static Money usd(long minor) {
    return Money.of(minor, USD);
  }

  private static void assertRejected(ThrowingCallable call, LedgerErrorCode code) {
    assertThatThrownBy(call)
        .isInstanceOfSatisfying(LedgerException.class, e -> assertThat(e.code()).isEqualTo(code));
  }
}
