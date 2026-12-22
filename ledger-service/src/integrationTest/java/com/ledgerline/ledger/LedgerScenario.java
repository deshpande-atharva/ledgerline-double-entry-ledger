package com.ledgerline.ledger;

import static com.ledgerline.ledger.domain.ChartOfAccountsTemplate.BANK_CASH;
import static com.ledgerline.ledger.domain.ChartOfAccountsTemplate.CUSTOMER_WALLETS;
import static com.ledgerline.ledger.domain.ChartOfAccountsTemplate.MERCHANT_PAYABLE;

import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AuthorizeHoldCommand;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingResult;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.time.Duration;
import java.time.Instant;
import java.util.List;
import java.util.UUID;

/** A freshly created USD ledger with shortcuts for the wallet flows used across tests. */
final class LedgerScenario {

  static final CurrencyCode USD = CurrencyCode.of("USD");

  final LedgerChart chart;
  private final PostingService posting;
  private final HoldService holds;
  private final BalanceService balances;

  LedgerScenario(
      LedgerSetupService setup,
      PostingService posting,
      HoldService holds,
      BalanceService balances) {
    this.chart = setup.createLedger("scenario-" + UUID.randomUUID(), USD);
    this.posting = posting;
    this.holds = holds;
    this.balances = balances;
  }

  static Money usd(long minor) {
    return Money.of(minor, USD);
  }

  LedgerId ledgerId() {
    return chart.ledger().id();
  }

  AccountId id(String code) {
    return chart.account(code).id();
  }

  AccountId wallet() {
    return id(CUSTOMER_WALLETS);
  }

  AccountId merchant() {
    return id(MERCHANT_PAYABLE);
  }

  AccountId cash() {
    return id(BANK_CASH);
  }

  PostingResult transfer(AccountId debit, AccountId credit, long minor) {
    return posting.post(
        TestPrincipals.SYSTEM,
        new PostingCommand(
            ledgerId(),
            "transfer",
            null,
            List.of(EntryLine.debit(debit, usd(minor)), EntryLine.credit(credit, usd(minor)))));
  }

  PostingResult fundWallet(long minor) {
    return transfer(cash(), wallet(), minor);
  }

  PostingResult spendWallet(long minor) {
    return transfer(wallet(), merchant(), minor);
  }

  Hold authorize(long minor) {
    return authorize(minor, Instant.now().plus(Duration.ofHours(1)));
  }

  Hold authorize(long minor, Instant expiresAt) {
    return holds.authorize(
        TestPrincipals.SYSTEM,
        new AuthorizeHoldCommand(
            ledgerId(), wallet(), merchant(), usd(minor), expiresAt, "hold", null));
  }

  long available(AccountId account) {
    return balances.current(account).available().amountMinor();
  }

  long posted(AccountId account) {
    return balances.current(account).posted().amountMinor();
  }

  long pending(AccountId account) {
    return balances.current(account).pending().amountMinor();
  }
}
