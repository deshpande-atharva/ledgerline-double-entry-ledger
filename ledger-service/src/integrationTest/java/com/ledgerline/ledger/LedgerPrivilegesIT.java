package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatCode;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.SpringIntegrationTest;
import java.sql.Connection;
import java.sql.SQLException;
import java.util.List;
import java.util.Map;
import java.util.TreeMap;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;

/** Table privileges of the runtime role, exercised through the application datasource. */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class LedgerPrivilegesIT extends SpringIntegrationTest {

  private static final String INSUFFICIENT_PRIVILEGE = "42501";

  @Autowired JdbcClient jdbc;

  @Test
  void runtimeRoleHasExactlyTheIntendedTablePrivileges() {
    Map<String, List<String>> grants = new TreeMap<>();
    jdbc.sql(
            "SELECT table_name, string_agg(privilege_type, ',' ORDER BY privilege_type) AS privs"
                + " FROM information_schema.role_table_grants"
                + " WHERE grantee = 'ledgerline_app' AND table_schema = 'ledger'"
                + " GROUP BY table_name")
        .query(rs -> {
          grants.put(rs.getString("table_name"), List.of(rs.getString("privs").split(",")));
        });

    assertThat(grants)
        .containsExactlyInAnyOrderEntriesOf(
            Map.of(
                "account_balances", List.of("INSERT", "SELECT", "UPDATE"),
                "accounts", List.of("INSERT", "SELECT"),
                "currencies", List.of("SELECT"),
                "entries", List.of("INSERT", "SELECT"),
                "flyway_schema_history", List.of("SELECT"),
                "ledger_transactions", List.of("INSERT", "SELECT"),
                "ledgers", List.of("INSERT", "SELECT"),
                "schema_info", List.of("INSERT", "SELECT")));
  }

  @Test
  void runtimeRoleCanInsertIntoEveryLedgerTableAndUpdateBalances() throws SQLException {
    try (Connection connection = dataSource.getConnection()) {
      connection.setAutoCommit(false);
      RawLedgerSql sql = new RawLedgerSql(connection);
      UUID ledger = sql.ledger("USD");
      UUID cash = sql.account(ledger, "CASH", "USD", "DEBIT", true);
      UUID wallet = sql.account(ledger, "WALLET", "USD", "CREDIT", false);
      UUID txn = sql.transaction(ledger, "POSTED");
      sql.entry(txn, ledger, cash, "USD", "DEBIT", 250, "POSTED", 1);
      sql.entry(txn, ledger, wallet, "USD", "CREDIT", 250, "POSTED", 1);
      int updated =
          sql.update(
              "UPDATE ledger.account_balances SET posted_credits = 250, version = 1"
                  + " WHERE account_id = ?",
              wallet);

      assertThat(updated).isEqualTo(1);
      assertThatCode(connection::commit).doesNotThrowAnyException();
    }
  }

  @ParameterizedTest
  @ValueSource(
      strings = {
        "UPDATE ledger.entries SET amount_minor = amount_minor",
        "DELETE FROM ledger.entries",
        "TRUNCATE ledger.entries",
        "UPDATE ledger.ledger_transactions SET description = description",
        "DELETE FROM ledger.ledger_transactions",
        "UPDATE ledger.accounts SET name = name",
        "DELETE FROM ledger.accounts",
        "UPDATE ledger.ledgers SET name = name",
        "DELETE FROM ledger.ledgers",
        "DELETE FROM ledger.account_balances",
        "TRUNCATE ledger.account_balances",
        "INSERT INTO ledger.currencies (code, minor_unit_exponent, name) VALUES ('XTS', 2, 'Test')",
        "UPDATE ledger.currencies SET name = name",
        "INSERT INTO ledger.flyway_schema_history (installed_rank, description, type, script,"
            + " installed_by, execution_time, success) VALUES (999, 'x', 'SQL', 'x', 'x', 0, true)",
        "DROP TRIGGER entries_immutable ON ledger.entries",
        "ALTER TABLE ledger.entries DISABLE TRIGGER ALL"
      })
  void runtimeRoleIsDeniedMutationOfHistoryAndReferenceData(String statement) throws SQLException {
    try (Connection connection = dataSource.getConnection();
        var sql = connection.createStatement()) {
      assertThatThrownBy(() -> sql.execute(statement))
          .isInstanceOfSatisfying(
              SQLException.class,
              e -> assertThat(e.getSQLState()).isEqualTo(INSUFFICIENT_PRIVILEGE));
    }
  }
}
