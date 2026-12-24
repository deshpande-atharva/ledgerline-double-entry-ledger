package com.ledgerline.ledger;

import static com.ledgerline.ledger.RawLedgerSql.EFFECTIVE;
import static com.ledgerline.ledger.RawLedgerSql.SYSTEM_PRINCIPAL;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatCode;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.PostgresTestSupport;
import java.math.BigDecimal;
import java.sql.Connection;
import java.sql.SQLException;
import java.util.UUID;
import org.assertj.core.api.ThrowableAssert.ThrowingCallable;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.postgresql.util.PSQLException;

/**
 * Proves the database enforces FX conversion legs, arithmetic and HALF_EVEN rounding on its own:
 * every statement runs as the schema owner using raw SQL that bypasses the application.
 */
class FxDatabaseIT extends PostgresTestSupport {

  private Connection connection;
  private RawLedgerSql sql;
  private UUID ledger;
  private UUID usdWallet;
  private UUID eurWallet;
  private UUID gbpWallet;
  private UUID usdCash;
  private UUID eurPlain;
  private UUID usdPosition;
  private UUID eurPosition;
  private long version;

  @BeforeEach
  void createAccounts() throws SQLException {
    try (Connection setup = connectAsOwner()) {
      RawLedgerSql raw = new RawLedgerSql(setup);
      ledger = raw.ledger("USD");
      usdWallet = raw.account(ledger, "WALLET_USD", "USD", "CREDIT", true);
      eurWallet = raw.account(ledger, "WALLET_EUR", "EUR", "CREDIT", true);
      gbpWallet = raw.account(ledger, "WALLET_GBP", "GBP", "CREDIT", true);
      usdCash = raw.account(ledger, "CASH_USD", "USD", "DEBIT", true);
      eurPlain = raw.account(ledger, "PLAIN_EUR", "EUR", "DEBIT", true);
      usdPosition = position(raw, "USD");
      eurPosition = position(raw, "EUR");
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

  @Test
  void consistentConversionCommits() throws SQLException {
    UUID txn = legs("POSTED", eurPosition, 1_000, 1_084);
    record(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.5", "0.5");

    assertThatCode(connection::commit).doesNotThrowAnyException();
  }

  @Test
  void aConversionWithoutItsEventFailsAtCommit() throws SQLException {
    UUID txn = legs("POSTED", eurPosition, 1_000, 1_084);
    sql.update(
        insertSql(), recordParams(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.5", "0.5"));

    assertCommitFails("LL123", "fx_conversions row");
  }

  @Test
  void halfEvenTieRoundsDownToTheEvenNeighbour() throws SQLException {
    UUID txn = legs("POSTED", eurPosition, 1_000, 1_084);
    record(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.5", "0.5");
    connection.commit();
    UUID up = legs("POSTED", eurPosition, 1_000, 1_084);
    record(up, eurWallet, "EUR", 1_000, 1_084, "1.0835", "1083.5", "-0.5");

    assertThatCode(connection::commit).doesNotThrowAnyException();
  }

  @Test
  void legAmountsMustMatchTheRecord() throws SQLException {
    UUID txn = legs("POSTED", eurPosition, 1_000, 1_085);
    record(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.5", "0.5");

    assertCommitFails("LL081", "four posted legs");
  }

  @Test
  void positionLegMustUseTheFxPositionAccount() throws SQLException {
    UUID txn = legs("POSTED", eurPlain, 1_000, 1_084);
    record(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.5", "0.5");

    assertCommitFails("LL081", "four posted legs");
  }

  @Test
  void bothCurrenciesNeedAnFxPositionAccount() throws SQLException {
    UUID txn = sql.transaction(ledger, "POSTED", "FX_CONVERSION", null, EFFECTIVE);
    sql.entry(txn, ledger, usdWallet, "USD", "DEBIT", 1_000, "POSTED", ++version);
    sql.entry(txn, ledger, usdPosition, "USD", "CREDIT", 1_000, "POSTED", ++version);
    UUID gbpCash = gbpPlain();
    sql.entry(txn, ledger, gbpCash, "GBP", "DEBIT", 790, "POSTED", ++version);
    sql.entry(txn, ledger, gbpWallet, "GBP", "CREDIT", 790, "POSTED", ++version);
    record(txn, gbpWallet, "GBP", 1_000, 790, "0.79", "790", "0");

    assertCommitFails("LL082", "no FX position account");
  }

  @Test
  void fxConversionTransactionNeedsItsRecord() throws SQLException {
    legs("POSTED", eurPosition, 1_000, 1_084);

    assertCommitFails("LL080", "has 0 conversion records");
  }

  @Test
  void otherKindsMustNotHaveARecord() throws SQLException {
    UUID txn = sql.transaction(ledger, "POSTED", "STANDARD", null, EFFECTIVE);
    sql.entry(txn, ledger, usdWallet, "USD", "DEBIT", 1_000, "POSTED", ++version);
    sql.entry(txn, ledger, usdCash, "USD", "CREDIT", 1_000, "POSTED", ++version);
    record(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.5", "0.5");

    assertCommitFails("LL080", "of kind STANDARD has an FX conversion record");
  }

  @Test
  void aTransactionHasAtMostOneRecord() throws SQLException {
    UUID txn = legs("POSTED", eurPosition, 1_000, 1_084);
    record(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.5", "0.5");

    assertSqlState(
        () -> record(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.5", "0.5"),
        "23505",
        "fx_conversions_transaction_key");
  }

  @Test
  void conversionTransactionMustBePosted() throws SQLException {
    UUID txn = legs("PENDING", eurPosition, 1_000, 1_084);
    record(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.5", "0.5");

    assertCommitFails("LL081", "four posted legs");
  }

  @Test
  void entriesAppendedLaterAreRejected() throws SQLException {
    UUID txn = legs("POSTED", eurPosition, 1_000, 1_084);
    record(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.5", "0.5");
    connection.commit();

    sql.entry(txn, ledger, usdWallet, "USD", "DEBIT", 5, "POSTED", ++version);
    sql.entry(txn, ledger, usdCash, "USD", "CREDIT", 5, "POSTED", ++version);

    assertCommitFails("LL081", "four posted legs");
  }

  @Test
  void unroundedTargetMustBeTheExactProduct() throws SQLException {
    UUID txn = legs("POSTED", eurPosition, 1_000, 1_084);
    record(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.4", "0.4");

    assertCommitFails("LL083", "unrounded target");
  }

  @Test
  void exponentDifferenceIsPartOfTheProduct() throws SQLException {
    UUID jpyWallet;
    try (Connection setup = connectAsOwner()) {
      RawLedgerSql raw = new RawLedgerSql(setup);
      jpyWallet = raw.account(ledger, "WALLET_JPY", "JPY", "CREDIT", true);
      position(raw, "JPY");
    }
    UUID jpyPosition = roleAccount("JPY");
    UUID txn = legs("POSTED", jpyPosition, jpyWallet, "JPY", 10_000, 1_512_345);
    record(txn, jpyWallet, "JPY", 10_000, 1_512_345, "151.2345", "1512345", "0");

    assertCommitFails("LL083", "unrounded target");
  }

  @Test
  void residualMustAccountForTheRounding() throws SQLException {
    UUID txn = legs("POSTED", eurPosition, 1_000, 1_084);
    record(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.5", "0.4");

    assertCommitFails("LL084", "do not account for");
  }

  @Test
  void residualMustNotExceedHalfAMinorUnit() throws SQLException {
    UUID txn = legs("POSTED", eurPosition, 1_000, 1_083);
    record(txn, eurWallet, "EUR", 1_000, 1_083, "1.0845", "1084.5", "1.5");

    assertCommitFails("LL084", "do not account for");
  }

  @Test
  void roundingMustBeHalfEven() throws SQLException {
    UUID txn = legs("POSTED", eurPosition, 1_000, 1_083);
    record(txn, eurWallet, "EUR", 1_000, 1_083, "1.0835", "1083.5", "0.5");

    assertCommitFails("LL085", "HALF_EVEN");
  }

  @Test
  void currenciesMustDiffer() {
    assertSqlState(
        () ->
            record(
                legs("POSTED", eurPosition, 1_000, 1_084),
                usdCash,
                "USD",
                1_000,
                1_000,
                "1",
                "1000",
                "0"),
        "23514",
        "fx_conversions_currencies_differ");
  }

  @Test
  void rateScaleIsLimitedToTwelveDigits() {
    assertSqlState(
        () ->
            record(
                legs("POSTED", eurPosition, 1_000, 1_000),
                eurWallet,
                "EUR",
                1_000,
                1_000,
                "1.0000000000001",
                "1000.0000000001",
                "0.0000000001"),
        "23514",
        "fx_conversions_rate_valid");
  }

  @Test
  void roundingModeIsRestricted() {
    assertSqlState(
        () ->
            sql.update(
                insertSql().replace("'HALF_EVEN'", "'HALF_UP'"),
                recordParams(
                    legs("POSTED", eurPosition, 1_000, 1_085),
                    eurWallet,
                    "EUR",
                    1_000,
                    1_085,
                    "1.0845",
                    "1084.5",
                    "-0.5")),
        "23514",
        "fx_conversions_rounding_mode_valid");
  }

  @Test
  void recordsAreAppendOnly() throws SQLException {
    UUID txn = legs("POSTED", eurPosition, 1_000, 1_084);
    UUID id = record(txn, eurWallet, "EUR", 1_000, 1_084, "1.0845", "1084.5", "0.5");
    connection.commit();

    assertSqlState(
        () -> sql.update("UPDATE ledger.fx_conversions SET rate_source = 'x' WHERE id = ?", id),
        "LL086",
        "append-only");
    connection.rollback();
    assertSqlState(
        () -> sql.update("DELETE FROM ledger.fx_conversions WHERE id = ?", id),
        "LL086",
        "append-only");
    connection.rollback();
    assertSqlState(() -> sql.update("TRUNCATE ledger.fx_conversions"), "LL012", "append-only");
  }

  @Test
  void systemRoleIsImmutable() {
    assertSqlState(
        () -> sql.update("UPDATE ledger.accounts SET system_role = NULL WHERE id = ?", eurPosition),
        "LL087",
        "immutable");
  }

  @Test
  void oneFxPositionAccountPerCurrency() {
    assertSqlState(
        () -> position(sql, "EUR", "FX_POSITION_EUR_2"),
        "23505",
        "accounts_ledger_currency_system_role_key");
  }

  @Test
  void fxPositionAccountsMustAllowNegativeBalances() {
    assertSqlState(
        () ->
            sql.update(
                "INSERT INTO ledger.accounts (id, ledger_id, code, name, type, normal_balance,"
                    + " currency, allow_negative, system_role)"
                    + " VALUES (?, ?, 'FX_GBP', 'fx', 'ASSET', 'DEBIT', 'GBP', false,"
                    + " 'FX_POSITION')",
                UUID.randomUUID(),
                ledger),
        "23514",
        "accounts_fx_position_allows_negative");
  }

  private UUID legs(String status, UUID targetPosition, long source, long target)
      throws SQLException {
    return legs(status, targetPosition, eurWallet, "EUR", source, target);
  }

  private UUID legs(
      String status,
      UUID targetPosition,
      UUID targetAccount,
      String targetCurrency,
      long source,
      long target)
      throws SQLException {
    UUID txn = sql.transaction(ledger, status, "FX_CONVERSION", null, EFFECTIVE);
    sql.entry(txn, ledger, usdWallet, "USD", "DEBIT", source, status, ++version);
    sql.entry(txn, ledger, usdPosition, "USD", "CREDIT", source, status, ++version);
    sql.entry(txn, ledger, targetPosition, targetCurrency, "DEBIT", target, status, ++version);
    sql.entry(txn, ledger, targetAccount, targetCurrency, "CREDIT", target, status, ++version);
    return txn;
  }

  private UUID record(
      UUID txn,
      UUID target,
      String targetCurrency,
      long sourceMinor,
      long targetMinor,
      String rate,
      String unrounded,
      String residual)
      throws SQLException {
    Object[] params =
        recordParams(
            txn, target, targetCurrency, sourceMinor, targetMinor, rate, unrounded, residual);
    sql.update(insertSql(), params);
    sql.publish("fx_conversions", (UUID) params[0], (UUID) params[0], (UUID) params[1]);
    return (UUID) params[0];
  }

  private static String insertSql() {
    return "INSERT INTO ledger.fx_conversions (id, ledger_id, transaction_id, source_account_id,"
        + " target_account_id, source_currency, target_currency, source_amount_minor,"
        + " target_amount_minor, rate, unrounded_target_minor, rounding_mode, residual_minor,"
        + " rate_source, quote_reference, created_by_api_key_id)"
        + " VALUES (?, ?, ?, ?, ?, 'USD', ?, ?, ?, ?, ?, 'HALF_EVEN', ?, 'desk', 'q-1', ?)";
  }

  private Object[] recordParams(
      UUID txn,
      UUID target,
      String targetCurrency,
      long sourceMinor,
      long targetMinor,
      String rate,
      String unrounded,
      String residual) {
    return new Object[] {
      UUID.randomUUID(),
      ledger,
      txn,
      usdWallet,
      target,
      targetCurrency,
      sourceMinor,
      targetMinor,
      new BigDecimal(rate),
      new BigDecimal(unrounded),
      new BigDecimal(residual),
      SYSTEM_PRINCIPAL
    };
  }

  private UUID position(RawLedgerSql raw, String currency) throws SQLException {
    return position(raw, currency, "FX_POSITION_" + currency);
  }

  private UUID position(RawLedgerSql raw, String currency, String code) throws SQLException {
    UUID id = UUID.randomUUID();
    raw.update(
        "INSERT INTO ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency,"
            + " allow_negative, system_role) VALUES (?, ?, ?, ?, 'ASSET', 'DEBIT', ?, true,"
            + " 'FX_POSITION')",
        id,
        ledger,
        code,
        "FX position " + currency,
        currency);
    raw.update(
        "INSERT INTO ledger.account_balances (account_id, normal_balance, allow_negative)"
            + " VALUES (?, 'DEBIT', true)",
        id);
    return id;
  }

  private UUID roleAccount(String currency) throws SQLException {
    try (var statement =
        connection.prepareStatement(
            "SELECT id FROM ledger.accounts WHERE ledger_id = ? AND currency = ?"
                + " AND system_role = 'FX_POSITION'")) {
      statement.setObject(1, ledger);
      statement.setString(2, currency);
      try (var rows = statement.executeQuery()) {
        assertThat(rows.next()).isTrue();
        return rows.getObject(1, UUID.class);
      }
    }
  }

  private UUID gbpPlain() throws SQLException {
    try (Connection setup = connectAsOwner()) {
      return new RawLedgerSql(setup).account(ledger, "PLAIN_GBP", "GBP", "DEBIT", true);
    }
  }

  private void assertCommitFails(String sqlState, String messagePart) {
    assertSqlState(connection::commit, sqlState, messagePart);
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
