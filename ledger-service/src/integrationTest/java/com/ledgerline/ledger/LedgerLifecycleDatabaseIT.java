package com.ledgerline.ledger;

import static com.ledgerline.ledger.RawLedgerSql.EFFECTIVE;
import static com.ledgerline.ledger.RawLedgerSql.SYSTEM_PRINCIPAL;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatCode;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.PostgresTestSupport;
import java.sql.Connection;
import java.sql.SQLException;
import java.time.OffsetDateTime;
import java.util.UUID;
import org.assertj.core.api.ThrowableAssert.ThrowingCallable;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Nested;
import org.junit.jupiter.api.Test;
import org.postgresql.util.PSQLException;

/**
 * Proves the database enforces the hold lifecycle, reversal rules and accounting periods on its
 * own: every statement runs as the schema owner using raw SQL that bypasses the application.
 */
class LedgerLifecycleDatabaseIT extends PostgresTestSupport {

  private Connection connection;
  private RawLedgerSql sql;
  private UUID ledger;
  private UUID cash;
  private UUID wallet;

  @BeforeEach
  void createAccounts() throws SQLException {
    try (Connection setup = connectAsOwner()) {
      RawLedgerSql raw = new RawLedgerSql(setup);
      ledger = raw.ledger("USD");
      cash = raw.account(ledger, "CASH", "USD", "DEBIT", true);
      wallet = raw.account(ledger, "WALLET", "USD", "CREDIT", true);
    }
    connection = connectAsOwner();
    connection.setAutoCommit(false);
    sql = new RawLedgerSql(connection);
  }

  @AfterEach
  void close() throws SQLException {
    connection.rollback();
    connection.close();
  }

  @Nested
  class TransactionKinds {

    @Test
    void kindIsImmutable() throws SQLException {
      UUID txn = posted(cash, wallet, 100);
      connection.commit();

      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.ledger_transactions SET kind = 'ADJUSTMENT',"
                      + " reason = 'x' WHERE id = ?",
                  txn),
          "LL020",
          "");
    }

    @Test
    void reversalKindAndLinkGoTogether() throws SQLException {
      UUID target = posted(cash, wallet, 100);

      assertSqlState(
          () -> sql.transaction(ledger, "POSTED", "REVERSAL", null, EFFECTIVE),
          "23514",
          "ledger_transactions_reversal_link");
      connection.rollback();
      UUID committed = posted(cash, wallet, 100);
      connection.commit();
      assertSqlState(
          () -> sql.transaction(ledger, "POSTED", "STANDARD", committed, EFFECTIVE),
          "23514",
          "ledger_transactions_reversal_link");
    }

    @Test
    void adjustmentRequiresAReason() {
      assertSqlState(
          () -> sql.transaction(ledger, "POSTED", "ADJUSTMENT", null, EFFECTIVE),
          "23514",
          "ledger_transactions_adjustment_reason");
    }

    @Test
    void unknownKindIsRejected() {
      assertSqlState(
          () -> sql.transaction(ledger, "POSTED", "TRANSFER", null, EFFECTIVE),
          "23514",
          "ledger_transactions_kind_valid");
    }
  }

  @Nested
  class Reversals {

    @Test
    void exactMirrorCommits() throws SQLException {
      UUID target = posted(cash, wallet, 100);
      reversal(target, wallet, cash, 100);

      assertThatCode(connection::commit).doesNotThrowAnyException();
    }

    @Test
    void mirrorWithADifferentAmountFailsAtCommit() throws SQLException {
      UUID target = posted(cash, wallet, 100);
      reversal(target, wallet, cash, 99);

      assertSqlState(connection::commit, "LL041", "does not mirror");
    }

    @Test
    void mirrorWithUnflippedDirectionsFailsAtCommit() throws SQLException {
      UUID target = posted(cash, wallet, 100);
      reversal(target, cash, wallet, 100);

      assertSqlState(connection::commit, "LL041", "does not mirror");
    }

    @Test
    void secondReversalOfTheSameTransactionIsRejected() throws SQLException {
      UUID target = posted(cash, wallet, 100);
      reversal(target, wallet, cash, 100);

      assertSqlState(
          () -> sql.transaction(ledger, "POSTED", "REVERSAL", target, EFFECTIVE),
          "23505",
          "ledger_transactions_reverses_key");
    }

    @Test
    void reversalOfAReversalFailsAtCommit() throws SQLException {
      UUID target = posted(cash, wallet, 100);
      UUID first = reversal(target, wallet, cash, 100);
      reversal(first, cash, wallet, 100);

      assertSqlState(connection::commit, "LL040", "cannot reverse");
    }

    @Test
    void reversalOfAPendingTransactionFailsAtCommit() throws SQLException {
      UUID target = sql.transaction(ledger, "PENDING");
      sql.entry(target, ledger, cash, "USD", "DEBIT", 100, "PENDING", nextVersion());
      sql.entry(target, ledger, wallet, "USD", "CREDIT", 100, "PENDING", nextVersion());
      reversal(target, wallet, cash, 100);

      assertSqlState(connection::commit, "LL040", "cannot reverse");
    }

    @Test
    void reversalEffectiveBeforeItsTargetFailsAtCommit() throws SQLException {
      UUID target = posted(cash, wallet, 100);
      UUID early = sql.transaction(ledger, "POSTED", "REVERSAL", target, EFFECTIVE.minusDays(1));
      sql.entry(
          early,
          ledger,
          wallet,
          "USD",
          "DEBIT",
          100,
          "POSTED",
          nextVersion(),
          EFFECTIVE.minusDays(1));
      sql.entry(
          early,
          ledger,
          cash,
          "USD",
          "CREDIT",
          100,
          "POSTED",
          nextVersion(),
          EFFECTIVE.minusDays(1));

      assertSqlState(connection::commit, "LL040", "cannot reverse");
    }

    @Test
    void reversalAcrossLedgersIsRejected() throws SQLException {
      UUID target = posted(cash, wallet, 100);
      UUID other = sql.ledger("USD");

      assertSqlState(
          () -> sql.transaction(other, "POSTED", "REVERSAL", target, EFFECTIVE),
          "23503",
          "ledger_transactions_reverses_fk");
    }
  }

  @Nested
  class Holds {

    @Test
    void consistentAuthorizationCommits() throws SQLException {
      authorize(100);

      assertThatCode(connection::commit).doesNotThrowAnyException();
    }

    @Test
    void holdMustBeCreatedAuthorized() throws SQLException {
      UUID auth = authorization(100);

      assertSqlState(
          () ->
              sql.update(
                  "INSERT INTO ledger.holds (id, ledger_id, authorization_transaction_id,"
                      + " source_account_id, destination_account_id, currency,"
                      + " authorized_amount_minor, state, expires_at, created_by_api_key_id,"
                      + " captured_amount_minor, capture_transaction_id, closed_at)"
                      + " VALUES (?, ?, ?, ?, ?, 'USD', 100, 'CAPTURED', ?, ?, 100, ?, now())",
                  UUID.randomUUID(),
                  ledger,
                  auth,
                  wallet,
                  cash,
                  RawLedgerSql.OPEN_UNTIL,
                  SYSTEM_PRINCIPAL,
                  auth),
          "LL060",
          "created AUTHORIZED");
    }

    @Test
    void holdTransactionWithoutAHoldFailsAtCommit() throws SQLException {
      authorization(100);

      assertSqlState(connection::commit, "LL063", "no hold referencing it");
    }

    @Test
    void holdAmountDifferentFromItsEntriesFailsAtCommit() throws SQLException {
      UUID auth = authorization(100);
      insertHold(auth, 90);

      assertSqlState(connection::commit, "LL062", "does not match the entries");
    }

    @Test
    void releaseArchivesTheAuthorizationAndCommits() throws SQLException {
      UUID hold = authorize(100);
      connection.commit();

      archive(hold);
      closeHold(hold, "RELEASED");

      assertThatCode(connection::commit).doesNotThrowAnyException();
      assertThat(status(authorizationOf(hold))).isEqualTo("ARCHIVED");
    }

    @Test
    void archivingWithoutClosingTheHoldFailsAtCommit() throws SQLException {
      UUID hold = authorize(100);
      connection.commit();

      archive(hold);

      assertSqlState(connection::commit, "LL062", "is AUTHORIZED but its authorization");
    }

    @Test
    void closingWithoutArchivingFailsAtCommit() throws SQLException {
      UUID hold = authorize(100);
      connection.commit();

      closeHold(hold, "RELEASED");

      assertSqlState(connection::commit, "LL062", "is RELEASED but its authorization");
    }

    @Test
    void terminalHoldsCannotChangeState() throws SQLException {
      UUID hold = authorize(100);
      connection.commit();
      archive(hold);
      closeHold(hold, "RELEASED");
      connection.commit();

      assertSqlState(() -> closeHold(hold, "EXPIRED"), "LL060", "RELEASED -> EXPIRED");
      connection.rollback();
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.holds SET state = 'AUTHORIZED', closed_at = NULL,"
                      + " closed_by_api_key_id = NULL WHERE id = ?",
                  hold),
          "LL060",
          "RELEASED -> AUTHORIZED");
    }

    @Test
    void identityColumnsAreImmutable() throws SQLException {
      UUID hold = authorize(100);
      connection.commit();

      assertSqlState(
          () ->
              sql.update("UPDATE ledger.holds SET authorized_amount_minor = 50 WHERE id = ?", hold),
          "LL060",
          "AUTHORIZED -> AUTHORIZED");
    }

    @Test
    void capturedAmountAboveTheAuthorizedAmountViolatesTheRowCheck() throws SQLException {
      UUID hold = authorize(100);
      connection.commit();
      archive(hold);
      UUID capture = capture(150);

      assertSqlState(
          () -> captureHold(hold, 150, capture), "23514", "holds_captured_within_authorized");
    }

    @Test
    void capturedStateWithoutACapturedAmountViolatesTheStateCheck() throws SQLException {
      UUID hold = authorize(100);
      connection.commit();
      archive(hold);
      UUID capture = capture(100);

      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.holds SET state = 'CAPTURED', capture_transaction_id = ?,"
                      + " closed_at = now(), closed_by_api_key_id = ? WHERE id = ?",
                  capture,
                  SYSTEM_PRINCIPAL,
                  hold),
          "23514",
          "holds_state_consistent");
    }

    @Test
    void captureTransactionMustMoveTheCapturedAmount() throws SQLException {
      UUID hold = authorize(100);
      connection.commit();
      archive(hold);
      UUID capture = capture(70);
      captureHold(hold, 60, capture);

      assertSqlState(connection::commit, "LL062", "does not move the captured amount");
    }

    @Test
    void consistentCaptureCommits() throws SQLException {
      UUID hold = authorize(100);
      connection.commit();
      archive(hold);
      UUID capture = capture(60);
      captureHold(hold, 60, capture);

      assertThatCode(connection::commit).doesNotThrowAnyException();
    }

    @Test
    void archiveFunctionAcceptsOnlyPendingHoldAuthorizations() throws SQLException {
      UUID standard = posted(cash, wallet, 100);

      assertSqlState(
          () -> sql.update("SELECT count(*) FROM ledger.archive_hold_authorization(?)", standard),
          "LL064",
          "not a pending hold authorization");
    }

    @Test
    void holdsAreNeverDeletedOrTruncated() throws SQLException {
      UUID hold = authorize(100);
      connection.commit();

      assertSqlState(
          () -> sql.update("DELETE FROM ledger.holds WHERE id = ?", hold), "LL061", "retained");
      connection.rollback();
      assertSqlState(() -> sql.update("TRUNCATE ledger.holds CASCADE"), "LL012", "append-only");
    }
  }

  @Nested
  class Periods {

    private UUID periodLedger;
    private UUID jan;
    private UUID feb;
    private UUID periodCash;
    private UUID periodWallet;

    @BeforeEach
    void periods() throws SQLException {
      periodLedger = sql.ledgerWithoutPeriods("USD");
      periodCash = sql.account(periodLedger, "CASH", "USD", "DEBIT", true);
      periodWallet = sql.account(periodLedger, "WALLET", "USD", "CREDIT", true);
      jan = sql.period(periodLedger, at("2021-01-01"), at("2021-02-01"));
      feb = sql.period(periodLedger, at("2021-02-01"), at("2021-03-01"));
      connection.commit();
    }

    @Test
    void transactionOutsideEveryPeriodIsRejected() {
      assertSqlState(
          () -> sql.transaction(periodLedger, "POSTED", "STANDARD", null, at("2021-03-01")),
          "LL070",
          "no accounting period");
    }

    @Test
    void transactionIntoAClosedPeriodIsRejected() throws SQLException {
      closePeriod(jan);
      connection.commit();

      assertSqlState(
          () -> sql.transaction(periodLedger, "POSTED", "STANDARD", null, at("2021-01-31")),
          "LL071",
          "is closed");
      connection.rollback();
      assertThatCode(
              () -> sql.transaction(periodLedger, "POSTED", "STANDARD", null, at("2021-02-01")))
          .doesNotThrowAnyException();
    }

    @Test
    void overlappingPeriodsAreRejected() {
      assertSqlState(
          () -> sql.period(periodLedger, at("2021-01-15"), at("2021-01-20")),
          "23P01",
          "accounting_periods_no_overlap");
    }

    @Test
    void closedPeriodCannotReopenOrChangeItsRange() throws SQLException {
      closePeriod(jan);
      connection.commit();

      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.accounting_periods SET status = 'OPEN', closed_at = NULL,"
                      + " closed_by_api_key_id = NULL WHERE id = ?",
                  jan),
          "LL072",
          "OPEN to CLOSED");
      connection.rollback();
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.accounting_periods SET ends_at = ends_at + interval '1 day'"
                      + " WHERE id = ?",
                  feb),
          "LL072",
          "OPEN to CLOSED");
    }

    @Test
    void periodsAreCreatedOpen() {
      assertSqlState(
          () ->
              sql.update(
                  "INSERT INTO ledger.accounting_periods (id, ledger_id, starts_at, ends_at,"
                      + " status, closed_at, closed_by_api_key_id)"
                      + " VALUES (?, ?, ?, ?, 'CLOSED', now(), ?)",
                  UUID.randomUUID(),
                  periodLedger,
                  at("2021-03-01"),
                  at("2021-04-01"),
                  SYSTEM_PRINCIPAL),
          "LL072",
          "created OPEN");
    }

    @Test
    void periodsCloseInOrder() {
      assertSqlState(() -> closePeriod(feb), "LL073", "earlier period is open");
    }

    @Test
    void periodCannotBeOpenedBeforeAClosedPeriod() throws SQLException {
      closePeriod(jan);
      connection.commit();

      assertSqlState(
          () -> sql.period(periodLedger, at("2020-12-01"), at("2021-01-01")),
          "LL074",
          "ends before a closed period");
    }

    @Test
    void periodsAndClosingBalancesAreRetainedAndImmutable() throws SQLException {
      closePeriod(jan);
      sql.update(
          "INSERT INTO ledger.period_closing_balances (period_id, account_id, currency,"
              + " posted_debits, posted_credits) VALUES (?, ?, 'USD', 0, 0)",
          jan,
          periodCash);
      connection.commit();

      assertSqlState(
          () -> sql.update("DELETE FROM ledger.accounting_periods WHERE id = ?", feb),
          "LL075",
          "retained");
      connection.rollback();
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.period_closing_balances SET posted_debits = 1"
                      + " WHERE period_id = ?",
                  jan),
          "LL076",
          "immutable");
      connection.rollback();
      assertSqlState(
          () -> sql.update("DELETE FROM ledger.period_closing_balances WHERE period_id = ?", jan),
          "LL075",
          "retained");
      connection.rollback();
      assertSqlState(
          () -> sql.update("TRUNCATE ledger.accounting_periods CASCADE"), "LL012", "append-only");
    }

    @Test
    void closingBalancesOnlyForClosedPeriods() {
      assertSqlState(
          () ->
              sql.update(
                  "INSERT INTO ledger.period_closing_balances (period_id, account_id, currency,"
                      + " posted_debits, posted_credits) VALUES (?, ?, 'USD', 0, 0)",
                  feb,
                  periodWallet),
          "LL076",
          "closed period");
    }

    private void closePeriod(UUID period) throws SQLException {
      sql.update(
          "UPDATE ledger.accounting_periods SET status = 'CLOSED', closed_at = now(),"
              + " closed_by_api_key_id = ? WHERE id = ?",
          SYSTEM_PRINCIPAL,
          period);
      UUID ledger =
          sql.queryUuid("SELECT ledger_id FROM ledger.accounting_periods WHERE id = ?", period);
      sql.publish("accounting_periods", period, period, ledger);
    }
  }

  private long version;

  private long nextVersion() {
    return ++version;
  }

  private UUID posted(UUID debit, UUID credit, long amount) throws SQLException {
    UUID txn = sql.transaction(ledger, "POSTED");
    sql.entry(txn, ledger, debit, "USD", "DEBIT", amount, "POSTED", nextVersion());
    sql.entry(txn, ledger, credit, "USD", "CREDIT", amount, "POSTED", nextVersion());
    return txn;
  }

  private UUID reversal(UUID target, UUID debit, UUID credit, long amount) throws SQLException {
    UUID txn = sql.transaction(ledger, "POSTED", "REVERSAL", target, EFFECTIVE);
    sql.entry(txn, ledger, debit, "USD", "DEBIT", amount, "POSTED", nextVersion());
    sql.entry(txn, ledger, credit, "USD", "CREDIT", amount, "POSTED", nextVersion());
    return txn;
  }

  private UUID authorization(long amount) throws SQLException {
    UUID txn = sql.transaction(ledger, "PENDING", "HOLD_AUTHORIZATION", null, EFFECTIVE);
    sql.entry(txn, ledger, wallet, "USD", "DEBIT", amount, "PENDING", nextVersion());
    sql.entry(txn, ledger, cash, "USD", "CREDIT", amount, "PENDING", nextVersion());
    return txn;
  }

  private UUID authorize(long amount) throws SQLException {
    return insertHold(authorization(amount), amount);
  }

  private UUID insertHold(UUID authorization, long amount) throws SQLException {
    UUID id = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.holds (id, ledger_id, authorization_transaction_id, source_account_id,"
            + " destination_account_id, currency, authorized_amount_minor, state, expires_at,"
            + " created_by_api_key_id) VALUES (?, ?, ?, ?, ?, 'USD', ?, 'AUTHORIZED', ?, ?)",
        id,
        ledger,
        authorization,
        wallet,
        cash,
        amount,
        RawLedgerSql.OPEN_UNTIL,
        SYSTEM_PRINCIPAL);
    return id;
  }

  private UUID capture(long amount) throws SQLException {
    UUID txn = sql.transaction(ledger, "POSTED", "HOLD_CAPTURE", null, EFFECTIVE);
    sql.entry(txn, ledger, wallet, "USD", "DEBIT", amount, "POSTED", nextVersion());
    sql.entry(txn, ledger, cash, "USD", "CREDIT", amount, "POSTED", nextVersion());
    return txn;
  }

  private void archive(UUID hold) throws SQLException {
    sql.execute("SELECT count(*) FROM ledger.archive_hold_authorization(?)", authorizationOf(hold));
  }

  private void closeHold(UUID hold, String state) throws SQLException {
    sql.update(
        "UPDATE ledger.holds SET state = ?, closed_at = now(), closed_by_api_key_id = ?"
            + " WHERE id = ?",
        state,
        SYSTEM_PRINCIPAL,
        hold);
  }

  private void captureHold(UUID hold, long amount, UUID capture) throws SQLException {
    sql.update(
        "UPDATE ledger.holds SET state = 'CAPTURED', captured_amount_minor = ?,"
            + " capture_transaction_id = ?, closed_at = now(), closed_by_api_key_id = ?"
            + " WHERE id = ?",
        amount,
        capture,
        SYSTEM_PRINCIPAL,
        hold);
  }

  private UUID authorizationOf(UUID hold) throws SQLException {
    try (var statement =
        connection.prepareStatement(
            "SELECT authorization_transaction_id FROM ledger.holds WHERE id = ?")) {
      statement.setObject(1, hold);
      try (var rs = statement.executeQuery()) {
        rs.next();
        return rs.getObject(1, UUID.class);
      }
    }
  }

  private String status(UUID transaction) throws SQLException {
    try (var statement =
        connection.prepareStatement("SELECT status FROM ledger.ledger_transactions WHERE id = ?")) {
      statement.setObject(1, transaction);
      try (var rs = statement.executeQuery()) {
        rs.next();
        return rs.getString(1);
      }
    }
  }

  private static OffsetDateTime at(String date) {
    return OffsetDateTime.parse(date + "T00:00:00Z");
  }

  private static void assertSqlState(ThrowingCallable call, String sqlState, String messagePart) {
    assertThatThrownBy(call)
        .isInstanceOfSatisfying(
            PSQLException.class,
            e -> {
              assertThat(e.getSQLState()).isEqualTo(sqlState);
              assertThat(e.getMessage()).contains(messagePart);
            });
  }
}
