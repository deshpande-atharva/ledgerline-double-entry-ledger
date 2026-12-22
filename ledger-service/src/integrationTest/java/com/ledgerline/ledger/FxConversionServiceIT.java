package com.ledgerline.ledger;

import static com.ledgerline.ledger.FxScenario.EUR;
import static com.ledgerline.ledger.FxScenario.JPY;
import static com.ledgerline.ledger.FxScenario.KWD;
import static com.ledgerline.ledger.FxScenario.USD;
import static com.ledgerline.ledger.HoldServiceIT.assertRejected;
import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.FxConversionService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.application.ReversalService;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountSpec;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.Direction;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.EntryStatus;
import com.ledgerline.ledger.domain.FxConversion;
import com.ledgerline.ledger.domain.FxConversionCommand;
import com.ledgerline.ledger.domain.FxPosition;
import com.ledgerline.ledger.domain.FxRate;
import com.ledgerline.ledger.domain.LedgerEntry;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerTransaction;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.SystemRole;
import com.ledgerline.ledger.domain.TransactionKind;
import com.ledgerline.ledger.domain.TransactionStatus;
import com.ledgerline.ledger.persistence.TransactionRepository;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import java.time.Instant;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.stream.Collectors;
import org.assertj.core.api.ThrowableAssert.ThrowingCallable;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;

@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class FxConversionServiceIT extends SpringIntegrationTest {

  @Autowired LedgerSetupService setup;
  @Autowired PostingService posting;
  @Autowired FxConversionService fx;
  @Autowired BalanceService balances;
  @Autowired ReversalService reversals;
  @Autowired TransactionRepository transactions;
  @Autowired VerificationService verification;
  @Autowired JdbcClient jdbc;

  private FxScenario s;

  @BeforeEach
  void scenario() {
    s = new FxScenario(setup, posting, fx, balances);
    s.fund(USD, 100_000);
    s.fund(KWD, 10_000);
  }

  @Test
  void conversionPostsFourLegsBalancedPerCurrencyAndRecordsTheRounding() {
    FxConversion c = s.convert(USD, EUR, 1_000, "1.0845");

    assertThat(c.sourceAmount()).isEqualTo(Money.of(1_000, USD));
    assertThat(c.targetAmount()).isEqualTo(Money.of(1_084, EUR));
    assertThat(c.rate()).isEqualByComparingTo("1.0845");
    assertThat(c.unroundedTargetMinor()).isEqualByComparingTo("1084.5");
    assertThat(c.residualMinor()).isEqualByComparingTo("0.5");
    assertThat(c.roundingMode()).isEqualTo("HALF_EVEN");
    assertThat(c.createdBy()).isEqualTo(TestPrincipals.SYSTEM);

    LedgerTransaction txn = transactions.find(c.transactionId()).orElseThrow();
    assertThat(txn.kind()).isEqualTo(TransactionKind.FX_CONVERSION);
    assertThat(txn.status()).isEqualTo(TransactionStatus.POSTED);
    assertThat(txn.entries())
        .extracting(LedgerEntry::accountId, LedgerEntry::direction, LedgerEntry::amount)
        .containsExactlyInAnyOrder(
            org.assertj.core.groups.Tuple.tuple(
                s.wallet(USD), Direction.DEBIT, Money.of(1_000, USD)),
            org.assertj.core.groups.Tuple.tuple(
                s.position(USD), Direction.CREDIT, Money.of(1_000, USD)),
            org.assertj.core.groups.Tuple.tuple(
                s.position(EUR), Direction.DEBIT, Money.of(1_084, EUR)),
            org.assertj.core.groups.Tuple.tuple(
                s.wallet(EUR), Direction.CREDIT, Money.of(1_084, EUR)));
    assertThat(txn.entries()).allMatch(e -> e.status() == EntryStatus.POSTED);

    assertThat(s.posted(s.wallet(USD))).isEqualTo(99_000);
    assertThat(s.posted(s.wallet(EUR))).isEqualTo(1_084);
    assertThat(positions())
        .containsEntry(USD, Money.of(-1_000, USD))
        .containsEntry(EUR, Money.of(1_084, EUR))
        .containsEntry(JPY, Money.of(0, JPY));
    assertThat(fx.find(c.id())).contains(c);
    assertThat(balances.trialBalance(s.ledgerId()))
        .allSatisfy((ccy, net) -> assertThat(net).isZero());
    assertClean();
  }

  @Test
  void exponentPairsConvertExactly() {
    FxConversion toJpy = s.convert(USD, JPY, 10_000, "151.2345");
    FxConversion toKwd = s.convert(JPY, KWD, 1_234, "0.0020315");
    FxConversion toUsd = s.convert(KWD, USD, 1_000, "3.2567");

    assertThat(toJpy.targetAmount()).isEqualTo(Money.of(15_123, JPY));
    assertThat(toJpy.residualMinor()).isEqualByComparingTo("0.45");
    assertThat(toKwd.targetAmount()).isEqualTo(Money.of(2_507, KWD));
    assertThat(toKwd.unroundedTargetMinor()).isEqualByComparingTo("2506.871");
    assertThat(toUsd.targetAmount()).isEqualTo(Money.of(326, USD));
    assertThat(toUsd.residualMinor()).isEqualByComparingTo("-0.33");
    assertClean();
  }

  @Test
  void reversingAConversionMirrorsAllFourLegsAndKeepsTheRecord() {
    FxConversion c = s.convert(USD, EUR, 2_500, "0.9213");

    LedgerTransaction reversal =
        reversals.reverse(TestPrincipals.SYSTEM, c.transactionId(), null, null);

    assertThat(reversal.kind()).isEqualTo(TransactionKind.REVERSAL);
    assertThat(reversal.entries()).hasSize(4);
    assertThat(s.posted(s.wallet(USD))).isEqualTo(100_000);
    assertThat(s.posted(s.wallet(EUR))).isZero();
    assertThat(positions())
        .containsEntry(USD, Money.of(0, USD))
        .containsEntry(EUR, Money.of(0, EUR));
    assertThat(fx.find(c.id())).contains(c);
    assertClean();
  }

  @Test
  void reversalThatWouldOverdrawTheTargetWalletIsRejected() {
    FxConversion c = s.convert(USD, EUR, 2_000, "1");
    spend(EUR, 1_500);

    assertRejected(
        () -> reversals.reverse(TestPrincipals.SYSTEM, c.transactionId(), null, null),
        LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
    assertClean();
  }

  @Test
  void ruleViolationsAreRejectedWithoutAnyEffect() {
    Account gbpWallet =
        s.open(
            "WALLET_GBP",
            AccountType.LIABILITY,
            NormalBalance.CREDIT,
            CurrencyCode.of("GBP"),
            true);
    FxScenario other = new FxScenario(setup, posting, fx, balances);

    unchanged(
        () -> s.convert(s.wallet(USD), s.cash(USD), Money.of(100, USD), "1"),
        LedgerErrorCode.FX_SAME_CURRENCY);
    unchanged(
        () -> s.convert(s.wallet(USD), gbpWallet.id(), Money.of(100, USD), "0.79"),
        LedgerErrorCode.FX_POSITION_ACCOUNT_MISSING);
    unchanged(() -> s.convert(USD, EUR, 1, "0.004"), LedgerErrorCode.FX_AMOUNT_TOO_SMALL);
    unchanged(
        () -> s.convert(s.wallet(USD), s.wallet(EUR), Money.of(100, EUR), "1"),
        LedgerErrorCode.CURRENCY_MISMATCH);
    unchanged(() -> s.convert(EUR, USD, 1, "1"), LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
    unchanged(
        () -> s.convert(s.wallet(USD), other.wallet(EUR), Money.of(100, USD), "1"),
        LedgerErrorCode.LEDGER_MISMATCH);
    unchanged(
        () ->
            s.convert(
                s.wallet(USD),
                com.ledgerline.ledger.domain.AccountId.of(UUID.randomUUID()),
                Money.of(100, USD),
                "1"),
        LedgerErrorCode.ACCOUNT_NOT_FOUND);
    unchanged(
        () -> s.convert(s.cash(KWD), s.cash(JPY), Money.of(Long.MAX_VALUE, KWD), "1"),
        LedgerErrorCode.AMOUNT_OVERFLOW);
    unchanged(
        () ->
            fx.convert(
                TestPrincipals.SYSTEM,
                new FxConversionCommand(
                    s.ledgerId(),
                    s.wallet(USD),
                    s.wallet(EUR),
                    Money.of(100, USD),
                    FxRate.parse("1"),
                    "desk",
                    "q",
                    null,
                    null,
                    Instant.parse("2001-01-01T00:00:00Z"))),
        LedgerErrorCode.PERIOD_NOT_FOUND);
    assertClean();
  }

  @Test
  void genericPostingCannotCreateAnFxConversion() {
    assertRejected(
        () ->
            posting.post(
                TestPrincipals.SYSTEM,
                new PostingCommand(
                    s.ledgerId(),
                    "fx",
                    null,
                    List.of(
                        EntryLine.debit(s.wallet(USD), Money.of(1, USD)),
                        EntryLine.credit(s.position(USD), Money.of(1, USD))),
                    null,
                    null,
                    TransactionKind.FX_CONVERSION,
                    null,
                    null)),
        LedgerErrorCode.TRANSACTION_KIND_NOT_ALLOWED);
  }

  @Test
  void templateFxPositionAccountCarriesTheRole() {
    Account template = s.chart.account(ChartOfAccountsTemplate.fxPositionCode(USD));

    assertThat(template.role()).contains(SystemRole.FX_POSITION);
    assertThat(template.allowNegative()).isTrue();
    assertThat(s.chart.account(ChartOfAccountsTemplate.CUSTOMER_WALLETS).role()).isEmpty();
  }

  @Test
  void aSecondFxPositionAccountForACurrencyIsRejected() {
    assertRejected(
        () ->
            setup.openAccount(
                s.ledgerId(),
                new AccountSpec(
                    "FX_POSITION_EUR_2",
                    "second",
                    AccountType.ASSET,
                    NormalBalance.DEBIT,
                    EUR,
                    true,
                    SystemRole.FX_POSITION)),
        LedgerErrorCode.DUPLICATE_SYSTEM_ROLE);
  }

  @Test
  void fxPositionAccountsMustAllowNegativeBalances() {
    assertRejected(
        () ->
            new AccountSpec(
                "FX_POSITION_GBP",
                "gbp",
                AccountType.ASSET,
                NormalBalance.DEBIT,
                CurrencyCode.of("GBP"),
                false,
                SystemRole.FX_POSITION),
        LedgerErrorCode.INVALID_SYSTEM_ROLE);
  }

  private void spend(CurrencyCode currency, long minor) {
    Money amount = Money.of(minor, currency);
    posting.post(
        TestPrincipals.SYSTEM,
        new PostingCommand(
            s.ledgerId(),
            "spend",
            null,
            List.of(
                EntryLine.debit(s.wallet(currency), amount),
                EntryLine.credit(s.cash(currency), amount))));
  }

  private Map<CurrencyCode, Money> positions() {
    return fx.positions(s.ledgerId()).stream()
        .collect(Collectors.toMap(p -> p.account().currency(), FxPosition::posted));
  }

  private void unchanged(ThrowingCallable call, LedgerErrorCode code) {
    long transactionsBefore = count("ledger_transactions");
    long conversionsBefore = count("fx_conversions");
    assertRejected(call, code);
    assertThat(count("ledger_transactions")).isEqualTo(transactionsBefore);
    assertThat(count("fx_conversions")).isEqualTo(conversionsBefore);
  }

  private long count(String table) {
    return jdbc.sql("SELECT count(*) FROM ledger." + table + " WHERE ledger_id = :ledger")
        .param("ledger", s.ledgerId().value())
        .query(Long.class)
        .single();
  }

  private void assertClean() {
    VerificationRun run = verification.run(s.ledgerId(), VerificationRun.Trigger.ON_DEMAND, null);
    assertThat(run.violations()).isEmpty();
  }
}
