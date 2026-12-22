package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.PostgresTestSupport;
import com.ledgerline.ledger.domain.Account;
import com.ledgerline.ledger.domain.AccountBalance;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.AccountType;
import com.ledgerline.ledger.domain.BalanceSums;
import com.ledgerline.ledger.domain.Direction;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.EntryStatus;
import com.ledgerline.ledger.domain.LedgerErrorCode;
import com.ledgerline.ledger.domain.LedgerException;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.NormalBalance;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.ledger.domain.PostingRules;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.sql.Savepoint;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import net.jqwik.api.Arbitraries;
import net.jqwik.api.Arbitrary;
import net.jqwik.api.Combinators;
import net.jqwik.api.ForAll;
import net.jqwik.api.Property;
import net.jqwik.api.Provide;
import net.jqwik.api.lifecycle.AfterContainer;
import net.jqwik.api.lifecycle.BeforeContainer;
import net.jqwik.api.statistics.Statistics;
import org.postgresql.util.PSQLException;

/**
 * The application's no-negative decision ({@link PostingRules#plan}) and the database backstop
 * ({@code account_balances_available_non_negative}) accept and reject exactly the same resulting
 * balance states, for both normal sides and for posted and pending lines. Each try writes the
 * candidate's resulting sums to a real balance row inside a savepoint that is rolled back.
 */
class NoNegativeDecisionPropertyIT extends PostgresTestSupport {

  static final int TRIES = 1000;

  private static final CurrencyCode USD = CurrencyCode.of("USD");

  private static Connection connection;
  private static LedgerId ledger;
  private static Map<NormalBalance, Account> accounts;

  @BeforeContainer
  static void createAccounts() throws SQLException {
    connection = connectAsOwner();
    RawLedgerSql raw = new RawLedgerSql(connection);
    UUID ledgerId = raw.ledger("USD");
    UUID debitNormal = raw.account(ledgerId, "NO_NEG_DEBIT", "USD", "DEBIT", false);
    UUID creditNormal = raw.account(ledgerId, "NO_NEG_CREDIT", "USD", "CREDIT", false);
    ledger = LedgerId.of(ledgerId);
    accounts =
        Map.of(
            NormalBalance.DEBIT,
            account(debitNormal, "NO_NEG_DEBIT", AccountType.ASSET, NormalBalance.DEBIT),
            NormalBalance.CREDIT,
            account(creditNormal, "NO_NEG_CREDIT", AccountType.LIABILITY, NormalBalance.CREDIT));
    connection.setAutoCommit(false);
  }

  @AfterContainer
  static void close() throws SQLException {
    if (connection != null) {
      connection.rollback();
      connection.close();
    }
  }

  private static Account account(UUID id, String code, AccountType type, NormalBalance normal) {
    return new Account(AccountId.of(id), ledger, code, code, type, normal, USD, false);
  }

  record Line(Direction direction, long amount) {}

  record Candidate(NormalBalance normal, BalanceSums start, EntryStatus status, List<Line> lines) {}

  @Property(tries = TRIES)
  void javaAndDatabaseAgreeOnEveryResultingBalance(@ForAll("candidates") Candidate candidate)
      throws SQLException {
    Account account = accounts.get(candidate.normal());
    BalanceSums resulting = candidate.start();
    for (Line line : candidate.lines()) {
      resulting = resulting.apply(line.direction(), candidate.status(), line.amount());
    }

    boolean javaAccepts = javaAccepts(account, candidate);
    boolean databaseAccepts = databaseAccepts(account, resulting);

    Statistics.label("decision").collect(javaAccepts ? "accepted" : "rejected");
    Statistics.label("shape").collect(candidate.normal(), candidate.status());
    assertThat(databaseAccepts)
        .as("database decision for %s resulting in %s", candidate, resulting)
        .isEqualTo(javaAccepts);
  }

  private static boolean javaAccepts(Account account, Candidate candidate) {
    List<EntryLine> lines =
        candidate.lines().stream()
            .map(l -> new EntryLine(account.id(), l.direction(), Money.of(l.amount(), USD)))
            .toList();
    PostingCommand command = new PostingCommand(ledger, "candidate", null, lines);
    try {
      PostingRules.plan(
          command,
          Map.of(account.id(), account),
          Map.of(account.id(), new AccountBalance(account.id(), candidate.start(), 0)),
          candidate.status());
      return true;
    } catch (LedgerException e) {
      assertThat(e.code()).isEqualTo(LedgerErrorCode.INSUFFICIENT_AVAILABLE_BALANCE);
      return false;
    }
  }

  private static boolean databaseAccepts(Account account, BalanceSums sums) throws SQLException {
    Savepoint savepoint = connection.setSavepoint();
    try (PreparedStatement update =
        connection.prepareStatement(
            "UPDATE ledger.account_balances SET posted_debits = ?, posted_credits = ?,"
                + " pending_debits = ?, pending_credits = ?, version = version + 1"
                + " WHERE account_id = ?")) {
      update.setLong(1, sums.postedDebits());
      update.setLong(2, sums.postedCredits());
      update.setLong(3, sums.pendingDebits());
      update.setLong(4, sums.pendingCredits());
      update.setObject(5, account.id().value());
      assertThat(update.executeUpdate()).isEqualTo(1);
      return true;
    } catch (PSQLException e) {
      assertThat(e.getSQLState()).isEqualTo("23514");
      assertThat(e.getMessage()).contains("account_balances_available_non_negative");
      return false;
    } finally {
      connection.rollback(savepoint);
    }
  }

  @Provide
  Arbitrary<Candidate> candidates() {
    Arbitrary<Long> small = Arbitraries.longs().between(0, 1_000);
    Arbitrary<Long> slack =
        Arbitraries.frequencyOf(
            net.jqwik.api.Tuple.of(1, Arbitraries.just(0L)),
            net.jqwik.api.Tuple.of(3, Arbitraries.longs().between(0, 50)),
            net.jqwik.api.Tuple.of(2, small));
    Arbitrary<Line> line =
        Combinators.combine(Arbitraries.of(Direction.class), Arbitraries.longs().between(1, 1_500))
            .as(Line::new);
    return Combinators.combine(
            Arbitraries.of(NormalBalance.class),
            small,
            small,
            small,
            slack,
            Arbitraries.of(EntryStatus.POSTED, EntryStatus.PENDING),
            line.list().ofMinSize(1).ofMaxSize(3))
        .as((normal, reducing, pendingReducing, otherPending, extra, status, lines) ->
            new Candidate(
                normal,
                validStart(normal, reducing, pendingReducing, otherPending, extra),
                status,
                lines));
  }

  /**
   * A starting state whose available balance is {@code extra} >= 0, so it satisfies the backstop:
   * the increasing posted side covers the reducing posted side plus the reducing pending side.
   */
  private static BalanceSums validStart(
      NormalBalance normal, long reducing, long pendingReducing, long otherPending, long extra) {
    long increasing = reducing + pendingReducing + extra;
    return normal == NormalBalance.CREDIT
        ? new BalanceSums(reducing, increasing, pendingReducing, otherPending)
        : new BalanceSums(increasing, reducing, otherPending, pendingReducing);
  }
}
