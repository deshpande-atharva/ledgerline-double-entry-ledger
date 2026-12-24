package com.ledgerline.ledger;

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
 * Proves the database enforces ledger invariants on its own: every statement here runs as the
 * schema owner, which has full table privileges, using raw SQL that bypasses the application.
 */
class LedgerDatabaseInvariantsIT extends PostgresTestSupport {

  private Connection connection;
  private RawLedgerSql sql;
  private UUID ledger;
  private UUID otherLedger;
  private UUID cashUsd;
  private UUID walletUsd;
  private UUID cashEur;
  private UUID otherLedgerCashUsd;

  @BeforeEach
  void createAccounts() throws SQLException {
    try (Connection setup = connectAsOwner()) {
      RawLedgerSql raw = new RawLedgerSql(setup);
      ledger = raw.ledger("USD");
      otherLedger = raw.ledger("USD");
      cashUsd = raw.account(ledger, "CASH_USD", "USD", "DEBIT", true);
      walletUsd = raw.account(ledger, "WALLET_USD", "USD", "CREDIT", false);
      cashEur = raw.account(ledger, "CASH_EUR", "EUR", "DEBIT", true);
      otherLedgerCashUsd = raw.account(otherLedger, "CASH_USD", "USD", "DEBIT", true);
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
  class Inv01Balancing {

    @Test
    void unbalancedTransactionFailsAtCommit() throws SQLException {
      UUID txn = sql.transaction(ledger, "POSTED");
      sql.entry(txn, ledger, cashUsd, "USD", "DEBIT", 100, "POSTED", 1);
      sql.entry(txn, ledger, walletUsd, "USD", "CREDIT", 99, "POSTED", 1);

      assertSqlState(connection::commit, "LL002", "is unbalanced");
    }

    @Test
    void balancedTransactionCommits() throws SQLException {
      UUID txn = sql.transaction(ledger, "POSTED");
      sql.entry(txn, ledger, cashUsd, "USD", "DEBIT", 100, "POSTED", 1);
      sql.entry(txn, ledger, walletUsd, "USD", "CREDIT", 100, "POSTED", 1);

      assertThatCode(connection::commit).doesNotThrowAnyException();
    }

    @Test
    void balanceIsCheckedPerCurrency() throws SQLException {
      UUID txn = sql.transaction(ledger, "POSTED");
      sql.entry(txn, ledger, cashUsd, "USD", "DEBIT", 100, "POSTED", 1);
      sql.entry(txn, ledger, walletUsd, "USD", "CREDIT", 100, "POSTED", 1);
      sql.entry(txn, ledger, cashEur, "EUR", "DEBIT", 5, "POSTED", 1);

      assertSqlState(connection::commit, "LL002", "POSTED EUR entries net to 5");
    }

    @Test
    void balanceIsCheckedSeparatelyForPostedAndPendingEntries() throws SQLException {
      UUID txn = sql.transaction(ledger, "POSTED");
      sql.entry(txn, ledger, cashUsd, "USD", "DEBIT", 100, "POSTED", 1);
      sql.entry(txn, ledger, walletUsd, "USD", "CREDIT", 100, "PENDING", 1);

      assertSqlState(connection::commit, "LL002", "PENDING USD entries net to -100");
    }

    @Test
    void transactionWithOnlyDebitsFailsAtCommit() throws SQLException {
      UUID txn = sql.transaction(ledger, "POSTED");
      sql.entry(txn, ledger, cashUsd, "USD", "DEBIT", 100, "POSTED", 1);
      sql.entry(txn, ledger, cashUsd, "USD", "DEBIT", 100, "POSTED", 2);

      assertSqlState(connection::commit, "LL001", "at least one debit and one credit");
    }

    @Test
    void singleEntryTransactionFailsAtCommit() throws SQLException {
      UUID txn = sql.transaction(ledger, "POSTED");
      sql.entry(txn, ledger, cashUsd, "USD", "DEBIT", 100, "POSTED", 1);

      assertSqlState(connection::commit, "LL003", "has 1 entries");
    }

    @Test
    void zeroEntryTransactionFailsAtCommit() throws SQLException {
      sql.transaction(ledger, "POSTED");

      assertSqlState(connection::commit, "LL003", "has 0 entries");
    }
  }

  @Nested
  class Inv02Immutability {

    private UUID postedTxn;
    private UUID postedEntry;

    @BeforeEach
    void postTransaction() throws SQLException {
      postedTxn = sql.transaction(ledger, "POSTED");
      postedEntry = sql.entry(postedTxn, ledger, cashUsd, "USD", "DEBIT", 100, "POSTED", 1);
      sql.entry(postedTxn, ledger, walletUsd, "USD", "CREDIT", 100, "POSTED", 1);
      connection.commit();
    }

    @Test
    void updatingAmountOfPostedEntryIsRejected() {
      assertSqlState(
          () -> sql.update("UPDATE ledger.entries SET amount_minor = 1 WHERE id = ?", postedEntry),
          "LL011",
          "is immutable");
    }

    @Test
    void discardingPostedEntryIsRejected() {
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.entries SET status = 'DISCARDED' WHERE id = ?", postedEntry),
          "LL011",
          "attempted POSTED -> DISCARDED");
    }

    @Test
    void deletingEntryIsRejected() {
      assertSqlState(
          () -> sql.update("DELETE FROM ledger.entries WHERE id = ?", postedEntry),
          "LL010",
          "append-only");
    }

    @Test
    void truncatingEntriesIsRejected() {
      assertSqlState(() -> sql.update("TRUNCATE ledger.entries"), "LL012", "truncate");
    }

    @Test
    void truncatingTransactionsIsRejected() {
      assertSqlState(
          () -> sql.update("TRUNCATE ledger.ledger_transactions CASCADE"), "LL012", "truncate");
    }

    @Test
    void illegalTransactionStatusTransitionsAreRejected() {
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.ledger_transactions SET status = 'PENDING' WHERE id = ?",
                  postedTxn),
          "LL020",
          "attempted POSTED -> PENDING");
    }

    @Test
    void postedTransactionCannotBeArchived() {
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.ledger_transactions SET status = 'ARCHIVED' WHERE id = ?",
                  postedTxn),
          "LL020",
          "attempted POSTED -> ARCHIVED");
    }

    @Test
    void transactionColumnsOtherThanStatusAreImmutable() {
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.ledger_transactions SET description = 'changed' WHERE id = ?",
                  postedTxn),
          "LL020",
          "is immutable");
    }

    @Test
    void deletingTransactionIsRejected() {
      assertSqlState(
          () -> sql.update("DELETE FROM ledger.ledger_transactions WHERE id = ?", postedTxn),
          "LL021",
          "append-only");
    }
  }

  @Nested
  class PendingLifecycle {

    private UUID pendingTxn;
    private UUID pendingDebit;
    private UUID pendingCredit;

    @BeforeEach
    void createPendingTransaction() throws SQLException {
      pendingTxn = sql.transaction(ledger, "PENDING");
      pendingDebit = sql.entry(pendingTxn, ledger, cashUsd, "USD", "DEBIT", 40, "PENDING", 1);
      pendingCredit = sql.entry(pendingTxn, ledger, walletUsd, "USD", "CREDIT", 40, "PENDING", 1);
      connection.commit();
    }

    @Test
    void discardingAllPendingEntriesAndArchivingIsAllowed() throws SQLException {
      sql.update(
          "UPDATE ledger.entries SET status = 'DISCARDED' WHERE id IN (?, ?)",
          pendingDebit,
          pendingCredit);
      sql.update(
          "UPDATE ledger.ledger_transactions SET status = 'ARCHIVED' WHERE id = ?", pendingTxn);

      assertThatCode(connection::commit).doesNotThrowAnyException();
    }

    @Test
    void pendingTransactionMayBePosted() throws SQLException {
      sql.update(
          "UPDATE ledger.ledger_transactions SET status = 'POSTED' WHERE id = ?", pendingTxn);
      sql.publish("ledger_transactions", pendingTxn, pendingTxn, ledger);

      assertThatCode(connection::commit).doesNotThrowAnyException();
    }

    @Test
    void discardingOnlyOneSideLeavesPendingUnbalancedAndFailsAtCommit() throws SQLException {
      sql.update("UPDATE ledger.entries SET status = 'DISCARDED' WHERE id = ?", pendingDebit);

      assertSqlState(connection::commit, "LL002", "PENDING USD entries net to -40");
    }

    @Test
    void discardingMayNotChangeOtherColumns() {
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.entries SET status = 'DISCARDED', amount_minor = 1 WHERE id = ?",
                  pendingDebit),
          "LL011",
          "is immutable");
    }

    @Test
    void discardedEntryCannotBeRevived() throws SQLException {
      sql.update(
          "UPDATE ledger.entries SET status = 'DISCARDED' WHERE id IN (?, ?)",
          pendingDebit,
          pendingCredit);
      connection.commit();

      assertSqlState(
          () ->
              sql.update("UPDATE ledger.entries SET status = 'PENDING' WHERE id = ?", pendingDebit),
          "LL011",
          "attempted DISCARDED -> PENDING");
    }
  }

  @Nested
  class Inv14AndLedgerIsolation {

    @Test
    void entryCurrencyMustEqualAccountCurrency() throws SQLException {
      UUID txn = sql.transaction(ledger, "POSTED");

      assertSqlState(
          () -> sql.entry(txn, ledger, cashUsd, "EUR", "DEBIT", 100, "POSTED", 1),
          "23503",
          "entries_account_fk");
    }

    @Test
    void entryAccountMustBelongToTheEntryLedger() throws SQLException {
      UUID txn = sql.transaction(ledger, "POSTED");

      assertSqlState(
          () -> sql.entry(txn, ledger, otherLedgerCashUsd, "USD", "DEBIT", 100, "POSTED", 1),
          "23503",
          "entries_account_fk");
    }

    @Test
    void entryLedgerMustEqualTransactionLedger() throws SQLException {
      UUID txn = sql.transaction(ledger, "POSTED");

      assertSqlState(
          () -> sql.entry(txn, otherLedger, otherLedgerCashUsd, "USD", "DEBIT", 100, "POSTED", 1),
          "23503",
          "entries_transaction_fk");
    }

    @Test
    void entryEffectiveTimeMustEqualTransactionEffectiveTime() throws SQLException {
      UUID txn = sql.transaction(ledger, "POSTED");
      OffsetDateTime different = RawLedgerSql.EFFECTIVE.plusSeconds(1);

      assertSqlState(
          () -> sql.entry(txn, ledger, cashUsd, "USD", "DEBIT", 100, "POSTED", 1, different),
          "23503",
          "entries_transaction_fk");
    }

    @Test
    void entryAmountMustBePositive() throws SQLException {
      UUID txn = sql.transaction(ledger, "POSTED");

      assertSqlState(
          () -> sql.entry(txn, ledger, cashUsd, "USD", "DEBIT", 0, "POSTED", 1),
          "23514",
          "entries_amount_positive");
    }

    @Test
    void accountVersionIsUniquePerAccount() throws SQLException {
      UUID txn = sql.transaction(ledger, "POSTED");
      sql.entry(txn, ledger, cashUsd, "USD", "DEBIT", 100, "POSTED", 1);

      assertSqlState(
          () -> sql.entry(txn, ledger, cashUsd, "USD", "DEBIT", 100, "POSTED", 1),
          "23505",
          "entries_account_version_key");
    }
  }

  @Nested
  class Inv04NoNegativeBackstop {

    @Test
    void balanceRowOfNoNegativeAccountCannotGoBelowZeroAvailable() {
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.account_balances SET posted_debits = 10, version = 1"
                      + " WHERE account_id = ?",
                  walletUsd),
          "23514",
          "account_balances_available_non_negative");
    }

    @Test
    void pendingDebitsCountAgainstAvailable() {
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.account_balances SET posted_credits = 10, pending_debits = 11,"
                      + " version = 1 WHERE account_id = ?",
                  walletUsd),
          "23514",
          "account_balances_available_non_negative");
    }

    @Test
    void accountsThatAllowNegativeMayGoBelowZero() throws SQLException {
      assertThat(
              sql.update(
                  "UPDATE ledger.account_balances SET posted_credits = 10, version = 1"
                      + " WHERE account_id = ?",
                  cashUsd))
          .isEqualTo(1);
    }

    @Test
    void rawSqlPostingThatOverdrawsANoNegativeAccountFailsOnTheBalanceUpdate() throws SQLException {
      UUID funding = sql.transaction(ledger, "POSTED");
      sql.entry(funding, ledger, cashUsd, "USD", "DEBIT", 100, "POSTED", 1);
      sql.entry(funding, ledger, walletUsd, "USD", "CREDIT", 100, "POSTED", 1);
      sql.update(
          "UPDATE ledger.account_balances SET posted_debits = 100, version = 1 WHERE account_id = ?",
          cashUsd);
      sql.update(
          "UPDATE ledger.account_balances SET posted_credits = 100, version = 1"
              + " WHERE account_id = ?",
          walletUsd);

      UUID spend = sql.transaction(ledger, "POSTED");
      sql.entry(spend, ledger, walletUsd, "USD", "DEBIT", 150, "POSTED", 2);
      sql.entry(spend, ledger, cashUsd, "USD", "CREDIT", 150, "POSTED", 2);
      sql.update(
          "UPDATE ledger.account_balances SET posted_credits = 150, version = 2"
              + " WHERE account_id = ?",
          cashUsd);

      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.account_balances SET posted_debits = 150, version = 2"
                      + " WHERE account_id = ?",
                  walletUsd),
          "23514",
          "account_balances_available_non_negative");
    }

    @Test
    void copiedAllowNegativeFlagCannotDivergeFromTheAccount() {
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.account_balances SET allow_negative = true WHERE account_id = ?",
                  walletUsd),
          "23503",
          "account_balances_account_fk");
    }

    @Test
    void copiedNormalBalanceCannotDivergeFromTheAccount() {
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.account_balances SET normal_balance = 'DEBIT'"
                      + " WHERE account_id = ?",
                  walletUsd),
          "23503",
          "account_balances_account_fk");
    }

    @Test
    void accountFlagsReferencedByTheBalanceRowCannotBeChanged() {
      assertSqlState(
          () ->
              sql.update(
                  "UPDATE ledger.accounts SET allow_negative = true WHERE id = ?", walletUsd),
          "23503",
          "account_balances_account_fk");
    }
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
