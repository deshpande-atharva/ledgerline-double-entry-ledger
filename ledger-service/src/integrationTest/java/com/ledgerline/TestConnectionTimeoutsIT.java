package com.ledgerline;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.Duration;
import org.junit.jupiter.api.Test;

/** Owner-role connections opened by tests wait a bounded time for locks instead of hanging. */
class TestConnectionTimeoutsIT extends PostgresTestSupport {

  private static final String LOCK_USD =
      "SELECT code FROM ledger.currencies WHERE code = 'USD' FOR UPDATE";

  @Test
  void ownerConnectionsCarryTheDefaultLockTimeout() throws SQLException {
    try (Connection connection = connectAsOwner();
        Statement statement = connection.createStatement();
        ResultSet rs = statement.executeQuery("SHOW lock_timeout")) {
      rs.next();
      assertThat(rs.getString(1)).isEqualTo(OWNER_LOCK_TIMEOUT);
    }
  }

  @Test
  void anOwnerConnectionBlockedBehindAnotherTransactionFailsInsteadOfHanging() throws SQLException {
    try (Connection holder = connectAsOwner();
        Connection waiter = connectAsOwner()) {
      holder.setAutoCommit(false);
      try (Statement statement = holder.createStatement()) {
        statement.executeQuery(LOCK_USD).close();
      }
      waiter.setAutoCommit(false);
      long started = System.nanoTime();
      assertThatThrownBy(
              () -> {
                try (Statement statement = waiter.createStatement()) {
                  statement.executeQuery(LOCK_USD).close();
                }
              })
          .isInstanceOf(SQLException.class)
          .satisfies(e -> assertThat(((SQLException) e).getSQLState()).isEqualTo("55P03"));
      Duration waited = Duration.ofNanos(System.nanoTime() - started);
      assertThat(waited).isBetween(Duration.ofSeconds(9), Duration.ofSeconds(30));
      waiter.rollback();
      holder.rollback();
    }
  }
}
