package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.PostgresTestSupport;
import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.BalanceService;
import com.ledgerline.ledger.application.LedgerSetupService;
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
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;
import net.jqwik.api.lifecycle.AfterContainer;
import net.jqwik.api.lifecycle.BeforeContainer;
import net.jqwik.api.statistics.Statistics;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.jdbc.core.simple.JdbcClient;

/**
 * Random sequences of postings, valid and invalid, run through {@link PostingService} against the
 * real database and compared with a naive reference model: a list of signed posted amounts per
 * account. The application is started directly because jqwik does not run Spring's test extension;
 * the container guard is applied by {@code startApplication}.
 */
class PostingPropertiesIT extends PostgresTestSupport {

  static final int TRIES = 100;

  private static final List<CurrencyCode> CURRENCIES =
      List.of(CurrencyCode.of("EUR"), CurrencyCode.of("JPY"), CurrencyCode.of("USD"));
  private static final CurrencyCode NEVER_USED = CurrencyCode.of("GBP");

  private static ConfigurableApplicationContext context;
  private static PostingService posting;
  private static BalanceService balances;
  private static LedgerSetupService setup;
  private static LedgerStateProbe probe;
  private static Account foreignAccount;

  @BeforeContainer
  static void startApplicationContext() {
    context = startApplication();
    posting = context.getBean(PostingService.class);
    balances = context.getBean(BalanceService.class);
    setup = context.getBean(LedgerSetupService.class);
    probe = new LedgerStateProbe(context.getBean(JdbcClient.class));
    foreignAccount = setup.createLedger("foreign", CurrencyCode.of("USD")).account("BANK_CASH");
  }

  @AfterContainer
  static void stopApplicationContext() {
    if (context != null) {
      context.close();
    }
  }

  record AccountSeed(NormalBalance side, CurrencyCode currency, boolean allowNegative) {}

  record Move(int group, int from, int to, long amount) {}

  enum Mutation {
    NONE,
    UNBALANCED,
    CURRENCY_MISMATCH,
    FOREIGN_ACCOUNT,
    UNKNOWN_ACCOUNT,
    ZERO_AMOUNT,
    SINGLE_ENTRY
  }

  record Op(List<Move> moves, Mutation mutation) {}

  record Scenario(List<AccountSeed> accounts, List<Op> ops) {}

  @Property(tries = TRIES)
  void postingSequencesMatchReferenceModel(@ForAll("scenarios") Scenario scenario) {
    LedgerChart chart = setup.createLedger("property", CurrencyCode.of("USD"));
    LedgerId ledgerId = chart.ledger().id();
    List<Account> accounts = new ArrayList<>();
    for (int i = 0; i < scenario.accounts().size(); i++) {
      AccountSeed seed = scenario.accounts().get(i);
      accounts.add(
          setup.openAccount(
              ledgerId,
              new AccountSpec(
                  "P" + i,
                  "Property " + i,
                  seed.side() == NormalBalance.DEBIT ? AccountType.ASSET : AccountType.LIABILITY,
                  seed.side(),
                  seed.currency(),
                  seed.allowNegative())));
    }
    List<List<Account>> groups = currencyGroups(accounts);
    Map<AccountId, List<Long>> history = new HashMap<>();
    accounts.forEach(a -> history.put(a.id(), new ArrayList<>(List.of(0L))));

    for (Op op : scenario.ops()) {
      List<EntryLine> lines = lines(op.moves(), groups);
      if (op.mutation() != Mutation.NONE) {
        PostingCommand bad =
            new PostingCommand(ledgerId, "invalid", null, mutate(lines, op.mutation()));
        LedgerStateProbe.State before = probe.capture(ledgerId);
        assertThatThrownBy(() -> posting.post(TestPrincipals.SYSTEM, bad))
            .isInstanceOfSatisfying(
                LedgerException.class,
                e -> assertThat(e.code()).isEqualTo(expectedCode(op.mutation())));
        assertThat(probe.capture(ledgerId)).isEqualTo(before);
        Statistics.label("outcome").collect(expectedCode(op.mutation()));
        continue;
      }
      Map<AccountId, Long> tentative = new HashMap<>();
      for (EntryLine line : lines) {
        Account account = byId(accounts, line.accountId());
        long current = tentative.getOrDefault(account.id(), last(history.get(account.id())));
        tentative.put(account.id(), current + signed(account, line));
      }
      boolean expectRejection =
          tentative.entrySet().stream()
              .anyMatch(e -> !byId(accounts, e.getKey()).allowNegative() && e.getValue() < 0);
      PostingCommand command = new PostingCommand(ledgerId, "valid", null, lines);
      if (expectRejection) {
        LedgerStateProbe.State before = probe.capture(ledgerId);
        assertThatThrownBy(() -> posting.post(TestPrincipals.SYSTEM, command))
            .isInstanceOfSatisfying(
                LedgerException.class,
                e ->
                    assertThat(e.code()).isEqualTo(LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE));
        assertThat(probe.capture(ledgerId)).isEqualTo(before);
        Statistics.label("outcome").collect(LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
        continue;
      }
      PostingResult result = posting.post(TestPrincipals.SYSTEM, command);
      for (EntryLine line : lines) {
        Account account = byId(accounts, line.accountId());
        List<Long> h = history.get(account.id());
        h.add(last(h) + signed(account, line));
      }
      result
          .balances()
          .forEach((id, snapshot) -> {
            assertThat(snapshot.posted().amountMinor()).isEqualTo(last(history.get(id)));
            assertThat(snapshot.version()).isEqualTo(history.get(id).size() - 1);
          });
      Statistics.label("outcome").collect("POSTED");
    }

    for (Account account : accounts) {
      List<Long> h = history.get(account.id());
      Money expected = Money.of(last(h), account.currency());
      assertThat(balances.current(account.id()))
          .isEqualTo(new BalanceSnapshot(account.id(), expected, expected, expected, h.size() - 1));
      for (int version = 0; version < h.size(); version++) {
        assertThat(balances.asOfVersion(account.id(), version).posted().amountMinor())
            .as("account %s at version %d", account.code(), version)
            .isEqualTo(h.get(version));
      }
    }
    assertThat(balances.balanceDrift(ledgerId)).isEmpty();
    assertThat(balances.trialBalance(ledgerId).values()).allMatch(net -> net == 0L);
  }

  private static LedgerErrorCode expectedCode(Mutation mutation) {
    return switch (mutation) {
      case UNBALANCED -> LedgerErrorCode.UNBALANCED;
      case CURRENCY_MISMATCH -> LedgerErrorCode.CURRENCY_MISMATCH;
      case FOREIGN_ACCOUNT -> LedgerErrorCode.LEDGER_MISMATCH;
      case UNKNOWN_ACCOUNT -> LedgerErrorCode.ACCOUNT_NOT_FOUND;
      case ZERO_AMOUNT -> LedgerErrorCode.INVALID_AMOUNT;
      case SINGLE_ENTRY -> LedgerErrorCode.TOO_FEW_ENTRIES;
      case NONE -> throw new IllegalArgumentException("not a mutation");
    };
  }

  private static List<EntryLine> mutate(List<EntryLine> lines, Mutation mutation) {
    List<EntryLine> result = new ArrayList<>(lines);
    EntryLine first = result.getFirst();
    switch (mutation) {
      case UNBALANCED ->
          result.set(
              0,
              new EntryLine(
                  first.accountId(),
                  first.direction(),
                  Money.of(first.amount().amountMinor() + 1, first.amount().currency())));
      case CURRENCY_MISMATCH ->
          result.set(
              0,
              new EntryLine(
                  first.accountId(),
                  first.direction(),
                  Money.of(first.amount().amountMinor(), NEVER_USED)));
      case FOREIGN_ACCOUNT ->
          result.set(0, new EntryLine(foreignAccount.id(), first.direction(), first.amount()));
      case UNKNOWN_ACCOUNT ->
          result.set(0, new EntryLine(AccountId.random(), first.direction(), first.amount()));
      case ZERO_AMOUNT ->
          result.set(
              0,
              new EntryLine(
                  first.accountId(), first.direction(), Money.zero(first.amount().currency())));
      case SINGLE_ENTRY -> result.subList(1, result.size()).clear();
      case NONE -> {}
    }
    return result;
  }

  private static List<EntryLine> lines(List<Move> moves, List<List<Account>> groups) {
    List<EntryLine> lines = new ArrayList<>();
    for (Move move : moves) {
      List<Account> group = groups.get(move.group() % groups.size());
      Account debit = group.get(move.from() % group.size());
      Account credit = group.get((move.from() + 1 + move.to() % (group.size() - 1)) % group.size());
      Money amount = Money.of(move.amount(), debit.currency());
      lines.add(EntryLine.debit(debit.id(), amount));
      lines.add(EntryLine.credit(credit.id(), amount));
    }
    return lines;
  }

  private static List<List<Account>> currencyGroups(List<Account> accounts) {
    Map<CurrencyCode, List<Account>> byCurrency = new TreeMap<>();
    accounts.forEach(a -> byCurrency.computeIfAbsent(a.currency(), c -> new ArrayList<>()).add(a));
    return byCurrency.values().stream().filter(g -> g.size() >= 2).toList();
  }

  private static long signed(Account account, EntryLine line) {
    boolean normalSide = line.direction().name().equals(account.normalBalance().name());
    return normalSide ? line.amount().amountMinor() : -line.amount().amountMinor();
  }

  private static Account byId(List<Account> accounts, AccountId id) {
    return accounts.stream().filter(a -> a.id().equals(id)).findFirst().orElseThrow();
  }

  private static long last(List<Long> values) {
    return values.getLast();
  }

  @Provide
  Arbitrary<Scenario> scenarios() {
    Arbitrary<AccountSeed> seed =
        Combinators.combine(
                Arbitraries.of(NormalBalance.class),
                Arbitraries.of(CURRENCIES),
                Arbitraries.frequency(
                    net.jqwik.api.Tuple.of(7, true), net.jqwik.api.Tuple.of(3, false)))
            .as(AccountSeed::new);
    Arbitrary<Move> move =
        Combinators.combine(
                Arbitraries.integers().between(0, 2),
                Arbitraries.integers().between(0, 5),
                Arbitraries.integers().between(0, 5),
                Arbitraries.longs().between(1, 10_000))
            .as(Move::new);
    Arbitrary<Op> op =
        Combinators.combine(
                move.list().ofMinSize(1).ofMaxSize(3),
                Arbitraries.frequency(
                    net.jqwik.api.Tuple.of(14, Mutation.NONE),
                    net.jqwik.api.Tuple.of(1, Mutation.UNBALANCED),
                    net.jqwik.api.Tuple.of(1, Mutation.CURRENCY_MISMATCH),
                    net.jqwik.api.Tuple.of(1, Mutation.FOREIGN_ACCOUNT),
                    net.jqwik.api.Tuple.of(1, Mutation.UNKNOWN_ACCOUNT),
                    net.jqwik.api.Tuple.of(1, Mutation.ZERO_AMOUNT),
                    net.jqwik.api.Tuple.of(1, Mutation.SINGLE_ENTRY)))
            .as(Op::new);
    return Combinators.combine(
            seed.list()
                .ofMinSize(2)
                .ofMaxSize(6)
                .filter(seeds ->
                    seeds.stream()
                        .collect(
                            java.util.stream.Collectors.groupingBy(
                                AccountSeed::currency, java.util.stream.Collectors.counting()))
                        .values()
                        .stream()
                        .anyMatch(n -> n >= 2)),
            op.list().ofMinSize(1).ofMaxSize(15))
        .as(Scenario::new);
  }
}
