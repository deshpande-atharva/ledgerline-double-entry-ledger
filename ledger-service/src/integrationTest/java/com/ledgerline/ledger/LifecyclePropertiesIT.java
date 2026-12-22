package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.PostgresTestSupport;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.HoldService;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.application.ReversalService;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountSpec;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.AuthorizeHoldCommand;
import com.ledgerline.ledger.domain.BalanceSnapshot;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.Hold;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.TransactionId;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import java.time.Duration;
import java.time.Instant;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.function.Supplier;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;
import net.jqwik.api.Tuple;
import net.jqwik.api.lifecycle.AfterContainer;
import net.jqwik.api.lifecycle.BeforeContainer;
import net.jqwik.api.statistics.Statistics;
import org.springframework.context.ConfigurableApplicationContext;

/**
 * Random sequences of fundings, spends, holds, captures, releases and reversals over a few
 * no-negative wallets, run through the application services against the real database and compared
 * after every step with a naive model: posted amounts per account plus the list of open holds. The
 * verifier must find nothing at the end of each sequence.
 */
class LifecyclePropertiesIT extends PostgresTestSupport {

  static final int TRIES = 60;
  private static final int WALLETS = 3;
  private static final long OPENING_FUNDS = 10_000;
  private static final CurrencyCode USD = CurrencyCode.of("USD");

  private static ConfigurableApplicationContext context;
  private static PostingService posting;
  private static HoldService holds;
  private static ReversalService reversals;
  private static BalanceService balances;
  private static LedgerSetupService setup;
  private static VerificationService verification;

  @BeforeContainer
  static void startApplicationContext() {
    context = startApplication();
    posting = context.getBean(PostingService.class);
    holds = context.getBean(HoldService.class);
    reversals = context.getBean(ReversalService.class);
    balances = context.getBean(BalanceService.class);
    setup = context.getBean(LedgerSetupService.class);
    verification = context.getBean(VerificationService.class);
  }

  @AfterContainer
  static void stopApplicationContext() {
    if (context != null) {
      context.close();
    }
  }

  enum Kind {
    FUND,
    SPEND,
    AUTHORIZE,
    CAPTURE,
    RELEASE,
    REVERSE
  }

  /** {@code target} picks a wallet, hold or transaction by index modulo what exists. */
  record Op(Kind kind, int target, long amount) {}

  /** Net effect of a posted transaction per account, in the account's normal-balance sign. */
  record Effect(TransactionId id, Map<AccountId, Long> deltas, boolean reversal) {}

  static final class OpenHold {
    final Hold hold;
    final int wallet;
    boolean open = true;

    OpenHold(Hold hold, int wallet) {
      this.hold = hold;
      this.wallet = wallet;
    }
  }

  @Property(tries = TRIES)
  void lifecycleSequencesMatchTheReferenceModel(@ForAll("operations") List<Op> ops) {
    LedgerChart chart = setup.createLedger("lifecycle-property", USD);
    LedgerId ledgerId = chart.ledger().id();
    AccountId cash = chart.account(ChartOfAccountsTemplate.BANK_CASH).id();
    AccountId merchant = chart.account(ChartOfAccountsTemplate.MERCHANT_PAYABLE).id();
    List<AccountId> wallets = new ArrayList<>();
    for (int i = 0; i < WALLETS; i++) {
      Account wallet =
          setup.openAccount(
              ledgerId,
              new AccountSpec(
                  "W" + i, "Wallet " + i, AccountType.LIABILITY, NormalBalance.CREDIT, USD, false));
      wallets.add(wallet.id());
    }
    Map<AccountId, Long> posted = new HashMap<>();
    List<OpenHold> openHolds = new ArrayList<>();
    List<Effect> effects = new ArrayList<>();
    List<TransactionId> reversed = new ArrayList<>();
    for (AccountId wallet : wallets) {
      TransactionId id = transfer(ledgerId, cash, wallet, OPENING_FUNDS);
      effects.add(apply(posted, id, Map.of(cash, OPENING_FUNDS, wallet, OPENING_FUNDS), false));
    }

    for (Op op : ops) {
      int w = op.target() % WALLETS;
      AccountId wallet = wallets.get(w);
      long available = posted.getOrDefault(wallet, 0L) - held(openHolds, w);
      switch (op.kind()) {
        case FUND -> {
          TransactionId id = transfer(ledgerId, cash, wallet, op.amount());
          effects.add(apply(posted, id, Map.of(cash, op.amount(), wallet, op.amount()), false));
          Statistics.label("outcome").collect("FUND");
        }
        case SPEND -> {
          if (available < op.amount()) {
            expect(
                () -> transfer(ledgerId, wallet, merchant, op.amount()),
                LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
          } else {
            TransactionId id = transfer(ledgerId, wallet, merchant, op.amount());
            effects.add(
                apply(posted, id, Map.of(wallet, -op.amount(), merchant, op.amount()), false));
            Statistics.label("outcome").collect("SPEND");
          }
        }
        case AUTHORIZE -> {
          Supplier<Hold> authorize =
              () ->
                  holds.authorize(
                      TestPrincipals.SYSTEM,
                      new AuthorizeHoldCommand(
                          ledgerId,
                          wallet,
                          merchant,
                          Money.of(op.amount(), USD),
                          Instant.now().plus(Duration.ofHours(1)),
                          null,
                          null));
          if (available < op.amount()) {
            expect(authorize::get, LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
          } else {
            openHolds.add(new OpenHold(authorize.get(), w));
            Statistics.label("outcome").collect("AUTHORIZE");
          }
        }
        case CAPTURE -> {
          if (openHolds.isEmpty()) {
            continue;
          }
          OpenHold target = openHolds.get(op.target() % openHolds.size());
          long authorized = target.hold.authorizedAmount().amountMinor();
          long amount = 1 + (op.amount() - 1) % authorized;
          if (!target.open) {
            expect(
                () -> holds.capture(TestPrincipals.SYSTEM, target.hold.id(), Money.of(amount, USD)),
                LedgerErrorCode.HOLD_NOT_AUTHORIZED);
          } else {
            Hold captured =
                holds.capture(TestPrincipals.SYSTEM, target.hold.id(), Money.of(amount, USD));
            target.open = false;
            effects.add(
                apply(
                    posted,
                    captured.captureTransactionId().orElseThrow(),
                    Map.of(wallets.get(target.wallet), -amount, merchant, amount),
                    false));
            Statistics.label("outcome").collect("CAPTURE");
          }
        }
        case RELEASE -> {
          if (openHolds.isEmpty()) {
            continue;
          }
          OpenHold target = openHolds.get(op.target() % openHolds.size());
          if (!target.open) {
            expect(
                () -> holds.release(TestPrincipals.SYSTEM, target.hold.id()),
                LedgerErrorCode.HOLD_NOT_AUTHORIZED);
          } else {
            holds.release(TestPrincipals.SYSTEM, target.hold.id());
            target.open = false;
            Statistics.label("outcome").collect("RELEASE");
          }
        }
        case REVERSE -> {
          if (effects.isEmpty()) {
            continue;
          }
          Effect target = effects.get(op.target() % effects.size());
          if (target.reversal()) {
            expect(
                () -> reversals.reverse(TestPrincipals.SYSTEM, target.id(), null, null),
                LedgerErrorCode.TRANSACTION_NOT_REVERSIBLE);
          } else if (reversed.contains(target.id())) {
            expect(
                () -> reversals.reverse(TestPrincipals.SYSTEM, target.id(), null, null),
                LedgerErrorCode.TRANSACTION_ALREADY_REVERSED);
          } else if (overdraws(target, posted, openHolds, wallets)) {
            expect(
                () -> reversals.reverse(TestPrincipals.SYSTEM, target.id(), null, null),
                LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
          } else {
            TransactionId id =
                reversals.reverse(TestPrincipals.SYSTEM, target.id(), null, null).id();
            Map<AccountId, Long> negated = new HashMap<>();
            target.deltas().forEach((a, d) -> negated.put(a, -d));
            effects.add(apply(posted, id, negated, true));
            reversed.add(target.id());
            Statistics.label("outcome").collect("REVERSE");
          }
        }
      }
      assertMatchesModel(posted, openHolds, wallets, cash, merchant);
    }

    VerificationRun run = verification.run(ledgerId, VerificationRun.Trigger.ON_DEMAND, null);
    assertThat(run.violations()).isEmpty();
  }

  private static TransactionId transfer(
      LedgerId ledgerId, AccountId debit, AccountId credit, long amount) {
    return posting
        .post(
            TestPrincipals.SYSTEM,
            new PostingCommand(
                ledgerId,
                "transfer",
                null,
                List.of(
                    EntryLine.debit(debit, Money.of(amount, USD)),
                    EntryLine.credit(credit, Money.of(amount, USD)))))
        .transactionId();
  }

  private static Effect apply(
      Map<AccountId, Long> posted,
      TransactionId id,
      Map<AccountId, Long> deltas,
      boolean reversal) {
    deltas.forEach((a, d) -> posted.merge(a, d, Long::sum));
    return new Effect(id, deltas, reversal);
  }

  private static long held(List<OpenHold> openHolds, int wallet) {
    return openHolds.stream()
        .filter(h -> h.open && h.wallet == wallet)
        .mapToLong(h -> h.hold.authorizedAmount().amountMinor())
        .sum();
  }

  private static boolean overdraws(
      Effect target,
      Map<AccountId, Long> posted,
      List<OpenHold> openHolds,
      List<AccountId> wallets) {
    for (int w = 0; w < wallets.size(); w++) {
      Long delta = target.deltas().get(wallets.get(w));
      if (delta != null
          && posted.getOrDefault(wallets.get(w), 0L) - delta - held(openHolds, w) < 0) {
        return true;
      }
    }
    return false;
  }

  private static void assertMatchesModel(
      Map<AccountId, Long> posted,
      List<OpenHold> openHolds,
      List<AccountId> wallets,
      AccountId cash,
      AccountId merchant) {
    long heldTotal = 0;
    for (int w = 0; w < wallets.size(); w++) {
      AccountId wallet = wallets.get(w);
      long expectedPosted = posted.getOrDefault(wallet, 0L);
      long held = held(openHolds, w);
      heldTotal += held;
      BalanceSnapshot actual = balances.current(wallet);
      assertThat(actual.posted().amountMinor()).isEqualTo(expectedPosted);
      assertThat(actual.pending().amountMinor()).isEqualTo(expectedPosted - held);
      assertThat(actual.available().amountMinor()).isEqualTo(expectedPosted - held);
      assertThat(actual.available().amountMinor()).isNotNegative();
    }
    BalanceSnapshot merchantBalance = balances.current(merchant);
    assertThat(merchantBalance.posted().amountMinor()).isEqualTo(posted.getOrDefault(merchant, 0L));
    assertThat(merchantBalance.pending().amountMinor())
        .isEqualTo(posted.getOrDefault(merchant, 0L) + heldTotal);
    assertThat(balances.current(cash).posted().amountMinor())
        .isEqualTo(posted.getOrDefault(cash, 0L));
  }

  private static void expect(Runnable call, LedgerErrorCode code) {
    assertThatThrownBy(call::run)
        .isInstanceOfSatisfying(LedgerException.class, e -> assertThat(e.code()).isEqualTo(code));
    Statistics.label("outcome").collect(code);
  }

  @Provide
  Arbitrary<List<Op>> operations() {
    Arbitrary<Op> op =
        Combinators.combine(
                Arbitraries.frequency(
                    Tuple.of(4, Kind.FUND),
                    Tuple.of(3, Kind.SPEND),
                    Tuple.of(4, Kind.AUTHORIZE),
                    Tuple.of(3, Kind.CAPTURE),
                    Tuple.of(2, Kind.RELEASE),
                    Tuple.of(3, Kind.REVERSE)),
                Arbitraries.integers().between(0, 1_000),
                Arbitraries.longs().between(1, 5_000))
            .as(Op::new);
    return op.list().ofMinSize(1).ofMaxSize(25);
  }
}
