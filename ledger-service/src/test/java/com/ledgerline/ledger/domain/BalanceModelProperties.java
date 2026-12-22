package com.ledgerline.ledger.domain;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.stream.Collectors;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;

/**
 * Compares the domain balance math with a deliberately naive reference: a flat list of entries
 * whose balances are recomputed by signed summation every time they are needed.
 */
class BalanceModelProperties {

  private static final LedgerId LEDGER = LedgerId.random();
  private static final List<CurrencyCode> CURRENCIES =
      List.of(CurrencyCode.of("USD"), CurrencyCode.of("JPY"), CurrencyCode.of("KWD"));

  record Scenario(List<Account> accounts, List<Txn> transactions) {}

  record Txn(EntryStatus status, List<EntryLine> lines) {}

  record RefEntry(AccountId accountId, Direction direction, long amount, EntryStatus status) {}

  @Property(tries = 300)
  void domainBalancesEqualNaiveReferenceAndTrialBalanceIsZero(
      @ForAll("scenarios") Scenario scenario) {
    Map<AccountId, Account> accounts =
        scenario.accounts().stream().collect(Collectors.toMap(Account::id, a -> a));
    Map<AccountId, AccountBalance> domain = new HashMap<>();
    scenario
        .accounts()
        .forEach(a -> domain.put(a.id(), new AccountBalance(a.id(), BalanceSums.ZERO, 0)));
    List<RefEntry> reference = new ArrayList<>();

    for (Txn txn : scenario.transactions()) {
      PostingCommand command = new PostingCommand(LEDGER, "p", null, txn.lines());
      PostingRules.validate(command, accounts);
      PostingPlan plan = PostingRules.plan(command, accounts, domain, txn.status());
      domain.putAll(plan.newBalances());
      txn.lines()
          .forEach(l ->
              reference.add(
                  new RefEntry(
                      l.accountId(), l.direction(), l.amount().amountMinor(), txn.status())));
    }

    for (Account account : scenario.accounts()) {
      Balances actual = domain.get(account.id()).sums().balances(account.normalBalance());
      assertThat(actual).isEqualTo(referenceBalances(account, reference));
      long entryCount = reference.stream().filter(e -> e.accountId().equals(account.id())).count();
      assertThat(domain.get(account.id()).version()).isEqualTo(entryCount);
    }
    Map<CurrencyCode, Long> trial = new HashMap<>();
    for (RefEntry e : reference) {
      if (e.status() == EntryStatus.POSTED) {
        long signed = e.direction() == Direction.DEBIT ? e.amount() : -e.amount();
        trial.merge(accounts.get(e.accountId()).currency(), signed, Long::sum);
      }
    }
    assertThat(trial.values()).allMatch(net -> net == 0);
    Map<CurrencyCode, Long> domainTrial = new HashMap<>();
    domain.forEach((id, b) ->
        domainTrial.merge(
            accounts.get(id).currency(),
            b.sums().postedDebits() - b.sums().postedCredits(),
            Long::sum));
    assertThat(domainTrial.values()).allMatch(net -> net == 0);
  }

  private static Balances referenceBalances(Account account, List<RefEntry> reference) {
    long posted = 0;
    long pendingNet = 0;
    long pendingAgainst = 0;
    for (RefEntry e : reference) {
      if (!e.accountId().equals(account.id())) {
        continue;
      }
      boolean onNormalSide = e.direction().name().equals(account.normalBalance().name());
      long signed = onNormalSide ? e.amount() : -e.amount();
      if (e.status() == EntryStatus.POSTED) {
        posted += signed;
      } else {
        pendingNet += signed;
        if (!onNormalSide) {
          pendingAgainst += e.amount();
        }
      }
    }
    return new Balances(posted, posted + pendingNet, posted - pendingAgainst);
  }

  @Provide
  Arbitrary<Scenario> scenarios() {
    Arbitrary<Account> account =
        Combinators.combine(
                Arbitraries.of(NormalBalance.class),
                Arbitraries.of(CURRENCIES),
                Arbitraries.integers().between(0, 999_999))
            .as((side, currency, n) ->
                new Account(
                    AccountId.random(),
                    LEDGER,
                    "A" + n,
                    "Account " + n,
                    side == NormalBalance.DEBIT ? AccountType.ASSET : AccountType.LIABILITY,
                    side,
                    currency,
                    true));
    return account
        .list()
        .ofMinSize(2)
        .ofMaxSize(8)
        .filter(BalanceModelProperties::hasCurrencyWithTwoAccounts)
        .flatMap(accounts ->
            transactions(accounts)
                .list()
                .ofMinSize(1)
                .ofMaxSize(25)
                .map(txns -> new Scenario(accounts, txns)));
  }

  private static boolean hasCurrencyWithTwoAccounts(List<Account> accounts) {
    return accounts.stream()
        .collect(Collectors.groupingBy(Account::currency, Collectors.counting()))
        .values()
        .stream()
        .anyMatch(n -> n >= 2);
  }

  private static Arbitrary<Txn> transactions(List<Account> accounts) {
    List<List<Account>> groups =
        accounts.stream().collect(Collectors.groupingBy(Account::currency)).values().stream()
            .filter(g -> g.size() >= 2)
            .toList();
    Arbitrary<List<EntryLine>> move =
        Arbitraries.of(groups)
            .flatMap(group ->
                Combinators.combine(
                        Arbitraries.integers().between(0, group.size() - 1),
                        Arbitraries.integers().between(1, group.size() - 1),
                        Arbitraries.longs().between(1, 1_000_000_000L))
                    .as((from, offset, amount) -> {
                      Account debit = group.get(from);
                      Account credit = group.get((from + offset) % group.size());
                      Money money = Money.of(amount, debit.currency());
                      return List.of(
                          EntryLine.debit(debit.id(), money), EntryLine.credit(credit.id(), money));
                    }));
    return Combinators.combine(
            Arbitraries.of(EntryStatus.POSTED, EntryStatus.PENDING),
            move.list().ofMinSize(1).ofMaxSize(4))
        .as((status, moves) -> new Txn(status, moves.stream().flatMap(List::stream).toList()));
  }
}
