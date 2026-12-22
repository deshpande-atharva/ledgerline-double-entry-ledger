package com.ledgerline.config;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.SpringIntegrationTest;
import com.ledgerline.ledger.application.LedgerConsistencyReader;
import com.ledgerline.ledger.application.LedgerSetupService;
import com.ledgerline.ledger.domain.ChartOfAccountsTemplate;
import com.ledgerline.ledger.domain.LedgerChart;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.Duration;
import java.util.UUID;
import javax.sql.DataSource;
import org.flywaydb.core.Flyway;
import org.junit.jupiter.api.Test;
import org.postgresql.util.PSQLException;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Connection-level timeout defaults of the application datasource, and the transaction-local
 * overrides that sit on top of them.
 */
@SpringBootTest(webEnvironment = SpringBootTest.WebEnvironment.NONE)
class DatabaseTimeoutsIT extends SpringIntegrationTest {

  @Autowired JdbcClient jdbc;
  @Autowired Flyway flyway;
  @Autowired TransactionTemplate transactions;
  @Autowired LedgerConsistencyReader reader;
  @Autowired LedgerSetupService setup;

  @Test
  void applicationConnectionsStartWithTheConfiguredDefaults() throws SQLException {
    try (Connection connection = dataSource.getConnection()) {
      assertThat(show(connection, "lock_timeout")).isEqualTo("5s");
      assertThat(show(connection, "statement_timeout")).isEqualTo("30s");
      assertThat(show(connection, "idle_in_transaction_session_timeout")).isEqualTo("1min");
      assertThat(show(connection, "current_user")).isEqualTo("ledgerline_app");
    }
  }

  @Test
  void flywayConnectionsKeepTheServerDefaults() throws SQLException {
    DataSource migrations = flyway.getConfiguration().getDataSource();
    try (Connection connection = migrations.getConnection()) {
      assertThat(show(connection, "current_user")).isEqualTo("ledgerline_owner");
      assertThat(show(connection, "lock_timeout")).isEqualTo("0");
      assertThat(show(connection, "statement_timeout")).isEqualTo("0");
      assertThat(show(connection, "idle_in_transaction_session_timeout")).isEqualTo("0");
    }
  }

  @Test
  void verifierRaisesTheStatementTimeoutForItsOwnTransactionOnly() {
    String inside =
        transactions.execute(status -> {
          reader.setStatementTimeout(Duration.ofMinutes(5));
          return jdbc.sql("SHOW statement_timeout").query(String.class).single();
        });

    assertThat(inside).isEqualTo("5min");
    assertThat(jdbc.sql("SHOW statement_timeout").query(String.class).single()).isEqualTo("30s");
  }

  @Test
  void lockWaitWithoutALocalTimeoutFailsWithinTheConnectionDefault() throws SQLException {
    LedgerChart chart = setup.createLedger("timeouts-" + UUID.randomUUID(), CurrencyCode.of("USD"));
    UUID account = chart.account(ChartOfAccountsTemplate.BANK_CASH).id().value();

    try (Connection holder = connectAsOwner();
        Connection waiter = dataSource.getConnection()) {
      holder.setAutoCommit(false);
      lockBalance(holder, account);
      waiter.setAutoCommit(false);

      long started = System.nanoTime();
      assertThatThrownBy(() -> lockBalance(waiter, account))
          .isInstanceOfSatisfying(
              PSQLException.class, e -> assertThat(e.getSQLState()).isEqualTo("55P03"));
      Duration waited = Duration.ofNanos(System.nanoTime() - started);

      assertThat(waited).isBetween(Duration.ofMillis(4_500), Duration.ofSeconds(15));
      waiter.rollback();
      holder.rollback();
    }
  }

  private static void lockBalance(Connection connection, UUID account) throws SQLException {
    try (PreparedStatement statement =
        connection.prepareStatement(
            "SELECT version FROM ledger.account_balances WHERE account_id = ? FOR UPDATE")) {
      statement.setObject(1, account);
      try (ResultSet rs = statement.executeQuery()) {
        rs.next();
      }
    }
  }

  private static String show(Connection connection, String setting) throws SQLException {
    String sql = setting.equals("current_user") ? "SELECT current_user" : "SHOW " + setting;
    try (Statement statement = connection.createStatement();
        ResultSet rs = statement.executeQuery(sql)) {
      rs.next();
      return rs.getString(1);
    }
  }
}
