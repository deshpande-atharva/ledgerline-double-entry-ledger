package com.ledgerline.ledger;

import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.time.OffsetDateTime;
import java.util.UUID;

/** Raw SQL against the ledger schema, bypassing the application, for database-level tests. */
final class RawLedgerSql {

  static final UUID SYSTEM_PRINCIPAL = new UUID(0, 0);

  static final OffsetDateTime EFFECTIVE = OffsetDateTime.parse("2026-12-01T10:00:00Z");

  private final Connection connection;

  RawLedgerSql(Connection connection) {
    this.connection = connection;
  }

  UUID ledger(String currency) throws SQLException {
    UUID id = UUID.randomUUID();
    update(
        "INSERT INTO ledger.ledgers (id, name, default_currency) VALUES (?, ?, ?)",
        id,
        "raw " + id,
        currency);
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
    return id;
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
}
