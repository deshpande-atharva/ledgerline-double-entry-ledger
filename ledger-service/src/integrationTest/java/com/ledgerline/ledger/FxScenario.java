package com.ledgerline.ledger;

import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.FxConversionService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountSpec;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.FxConversion;
import com.ledgerline.ledger.domain.FxConversionCommand;
import com.ledgerline.ledger.domain.FxRate;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.SystemRole;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;

/**
 * A USD ledger extended for FX: for EUR (exponent 2), JPY (0) and KWD (3) a no-negative customer
 * wallet, a cash account and an FX position account; USD uses the template's accounts.
 */
final class FxScenario {

  static final CurrencyCode USD = CurrencyCode.of("USD");
  static final CurrencyCode EUR = CurrencyCode.of("EUR");
  static final CurrencyCode JPY = CurrencyCode.of("JPY");
  static final CurrencyCode KWD = CurrencyCode.of("KWD");

  final LedgerChart chart;
  private final LedgerSetupService setup;
  private final PostingService posting;
  private final FxConversionService fx;
  private final BalanceService balances;
  private final Map<CurrencyCode, Account> wallets = new HashMap<>();
  private final Map<CurrencyCode, Account> cash = new HashMap<>();
  private final Map<CurrencyCode, Account> positions = new HashMap<>();

  FxScenario(
      LedgerSetupService setup,
      PostingService posting,
      FxConversionService fx,
      BalanceService balances) {
    this.setup = setup;
    this.posting = posting;
    this.fx = fx;
    this.balances = balances;
    this.chart = setup.createLedger("fx-" + UUID.randomUUID(), USD);
    wallets.put(USD, chart.account(ChartOfAccountsTemplate.CUSTOMER_WALLETS));
    cash.put(USD, chart.account(ChartOfAccountsTemplate.BANK_CASH));
    positions.put(USD, chart.account(ChartOfAccountsTemplate.fxPositionCode(USD)));
    for (CurrencyCode currency : List.of(EUR, JPY, KWD)) {
      wallets.put(
          currency,
          open("WALLET_" + currency, AccountType.LIABILITY, NormalBalance.CREDIT, currency, false));
      cash.put(
          currency,
          open("CASH_" + currency, AccountType.ASSET, NormalBalance.DEBIT, currency, true));
      positions.put(
          currency,
          setup.openAccount(
              ledgerId(),
              new AccountSpec(
                  ChartOfAccountsTemplate.fxPositionCode(currency),
                  "FX position " + currency,
                  AccountType.ASSET,
                  NormalBalance.DEBIT,
                  currency,
                  true,
                  SystemRole.FX_POSITION)));
    }
  }

  LedgerId ledgerId() {
    return chart.ledger().id();
  }

  AccountId wallet(CurrencyCode currency) {
    return wallets.get(currency).id();
  }

  AccountId cash(CurrencyCode currency) {
    return cash.get(currency).id();
  }

  AccountId position(CurrencyCode currency) {
    return positions.get(currency).id();
  }

  Account open(
      String code,
      AccountType type,
      NormalBalance normal,
      CurrencyCode currency,
      boolean allowNegative) {
    return setup.openAccount(
        ledgerId(), new AccountSpec(code, code, type, normal, currency, allowNegative));
  }

  void fund(CurrencyCode currency, long minor) {
    Money amount = Money.of(minor, currency);
    posting.post(
        TestPrincipals.SYSTEM,
        new PostingCommand(
            ledgerId(),
            "funding",
            null,
            List.of(
                EntryLine.debit(cash(currency), amount),
                EntryLine.credit(wallet(currency), amount))));
  }

  FxConversion convert(CurrencyCode from, CurrencyCode to, long sourceMinor, String rate) {
    return convert(wallet(from), wallet(to), Money.of(sourceMinor, from), rate);
  }

  FxConversion convert(AccountId source, AccountId target, Money amount, String rate) {
    return fx.convert(
        TestPrincipals.SYSTEM,
        new FxConversionCommand(
            ledgerId(),
            source,
            target,
            amount,
            FxRate.parse(rate),
            "test-desk",
            "quote-" + UUID.randomUUID(),
            "conversion",
            null,
            null));
  }

  long posted(AccountId account) {
    return balances.current(account).posted().amountMinor();
  }

  long available(AccountId account) {
    return balances.current(account).available().amountMinor();
  }
}
