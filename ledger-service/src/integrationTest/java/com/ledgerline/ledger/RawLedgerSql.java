package com.ledgerline.ledger;

import com.ledgerline.OutboxFixture;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.time.OffsetDateTime;
import java.util.UUID;

/** Raw SQL against the ledger schema, bypassing the application, for database-level tests. */
final class RawLedgerSql {

  static final UUID SYSTEM_PRINCIPAL = new UUID(0, 0);

  static final OffsetDateTime EFFECTIVE = OffsetDateTime.parse("2026-12-01T10:00:00Z");

  /** Raw ledgers get one open period wide enough for every fixture date. */
  static final OffsetDateTime OPEN_FROM = OffsetDateTime.parse("2020-01-01T00:00:00Z");

  static final OffsetDateTime OPEN_UNTIL = OffsetDateTime.parse("2030-01-01T00:00:00Z");

  private final Connection connection;

  RawLedgerSql(Connection connection) {
    this.connection = connection;
  }

  UUID ledger(String currency) throws SQLException {
    UUID id = ledgerWithoutPeriods(currency);
    period(id, OPEN_FROM, OPEN_UNTIL);
    return id;
  }

  UUID ledgerWithoutPeriods(String currency) throws SQLException {
    UUID id = UUID.randomUUID();
    update(
        "INSERT INTO ledger.ledgers (id, name, default_currency) VALUES (?, ?, ?)",
        id,
        "raw " + id,
        currency);
    return id;
  }

  UUID period(UUID ledgerId, OffsetDateTime startsAt, OffsetDateTime endsAt) throws SQLException {
    UUID id = UUID.randomUUID();
    update(
        "INSERT INTO ledger.accounting_periods (id, ledger_id, starts_at, ends_at)"
            + " VALUES (?, ?, ?, ?)",
        id,
        ledgerId,
        startsAt,
        endsAt);
    return id;
  }

  UUID account(UUID ledgerId, String code, String currency, String normal, boolean allowNegative)
      throws SQLException {
    UUID id = UUID.randomUUID();
    update(
        "INSERT INTO ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency,"
            + " allow_negative) VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        id,
        ledgerId,
        code,
        code,
        normal.equals("DEBIT") ? "ASSET" : "LIABILITY",
        normal,
        currency,
        allowNegative);
    update(
        "INSERT INTO ledger.account_balances (account_id, normal_balance, allow_negative)"
            + " VALUES (?, ?, ?)",
        id,
        normal,
        allowNegative);
    return id;
  }

  UUID transaction(UUID ledgerId, String status) throws SQLException {
    UUID id = UUID.randomUUID();
    update(
        "INSERT INTO ledger.ledger_transactions (id, ledger_id, status, effective_at,"
            + " created_by_api_key_id) VALUES (?, ?, ?, ?, ?)",
        id,
        ledgerId,
        status,
        EFFECTIVE,
        SYSTEM_PRINCIPAL);
    publishIfPosted(id, ledgerId, status);
    return id;
  }

  UUID transaction(
      UUID ledgerId, String status, String kind, UUID reverses, OffsetDateTime effectiveAt)
      throws SQLException {
    UUID id = UUID.randomUUID();
    update(
        "INSERT INTO ledger.ledger_transactions (id, ledger_id, status, kind,"
            + " reverses_transaction_id, effective_at, created_by_api_key_id)"
            + " VALUES (?, ?, ?, ?, ?, ?, ?)",
        id,
        ledgerId,
        status,
        kind,
        reverses,
        effectiveAt,
        SYSTEM_PRINCIPAL);
    publishIfPosted(id, ledgerId, status);
    return id;
  }

  void publish(String sourceTable, UUID sourceId, UUID aggregateId, UUID ledgerId)
      throws SQLException {
    OutboxFixture.insert(connection, sourceTable, sourceId, aggregateId, ledgerId);
  }

  private void publishIfPosted(UUID transactionId, UUID ledgerId, String status)
      throws SQLException {
    if (status.equals("POSTED")) {
      OutboxFixture.insert(
          connection, "ledger_transactions", transactionId, transactionId, ledgerId);
    }
  }

  UUID entry(
      UUID transactionId,
      UUID ledgerId,
      UUID accountId,
      String currency,
      String direction,
      long amount,
      String status,
      long accountVersion)
      throws SQLException {
    return entry(
        transactionId,
        ledgerId,
        accountId,
        currency,
        direction,
        amount,
        status,
        accountVersion,
        EFFECTIVE);
  }

  UUID entry(
      UUID transactionId,
      UUID ledgerId,
      UUID accountId,
      String currency,
      String direction,
      long amount,
      String status,
      long accountVersion,
      OffsetDateTime effectiveAt)
      throws SQLException {
    UUID id = UUID.randomUUID();
    update(
        "INSERT INTO ledger.entries (id, transaction_id, ledger_id, account_id, currency,"
            + " direction, amount_minor, status, effective_at, account_version)"
            + " VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
        id,
        transactionId,
        ledgerId,
        accountId,
        currency,
        direction,
        amount,
        status,
        effectiveAt,
        accountVersion);
    return id;
  }

  int update(String sql, Object... params) throws SQLException {
    try (PreparedStatement statement = connection.prepareStatement(sql)) {
      for (int i = 0; i < params.length; i++) {
        statement.setObject(i + 1, params[i]);
      }
      return statement.executeUpdate();
    }
  }

  UUID queryUuid(String sql, Object... params) throws SQLException {
    try (PreparedStatement statement = connection.prepareStatement(sql)) {
      for (int i = 0; i < params.length; i++) {
        statement.setObject(i + 1, params[i]);
      }
      try (var rs = statement.executeQuery()) {
        rs.next();
        return rs.getObject(1, UUID.class);
      }
    }
  }

  void execute(String sql, Object... params) throws SQLException {
    try (PreparedStatement statement = connection.prepareStatement(sql)) {
      for (int i = 0; i < params.length; i++) {
        statement.setObject(i + 1, params[i]);
      }
      statement.execute();
    }
  }
}
