package com.ledgerline.outbox;

import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.Properties;
import org.slf4j.Logger;
import org.slf4j.LoggerFactory;

/**
 * Leadership of the outbox relay: a session-level advisory lock held by a dedicated database
 * connection outside the pool. The lock is released when the session ends, so a relay that crashes
 * or loses its connection gives up leadership without any cleanup, and a passive relay takes over
 * on its next attempt.
 */
class RelayLeadership implements AutoCloseable {

  static final long LOCK_KEY = 0x4c65646765724f75L;

  private static final Logger log = LoggerFactory.getLogger(RelayLeadership.class);

  private final String url;
  private final Properties properties;
  private Connection connection;

  RelayLeadership(String url, String user, String password) {
    this.url = url;
    this.properties = new Properties();
    properties.setProperty("user", user);
    properties.setProperty("password", password);
    properties.setProperty("ApplicationName", "ledgerline-outbox-relay");
    properties.setProperty("options", "-c statement_timeout=10s");
  }

  /**
   * Returns whether this relay is the leader, trying to become it if it is not. A leader confirms
   * on every call that its session still holds the lock.
   */
  synchronized boolean holdOrAcquire() {
    try {
      if (connection == null || connection.isClosed()) {
        connection = DriverManager.getConnection(url, properties);
        connection.setAutoCommit(true);
      }
      if (holds()) {
        return true;
      }
      try (PreparedStatement s = connection.prepareStatement("SELECT pg_try_advisory_lock(?)")) {
        s.setLong(1, LOCK_KEY);
        try (ResultSet rs = s.executeQuery()) {
          rs.next();
          boolean acquired = rs.getBoolean(1);
          if (acquired) {
            log.info("Outbox relay became the leader");
          }
          return acquired;
        }
      }
    } catch (SQLException e) {
      log.warn("Outbox relay leadership check failed: {}", e.getMessage());
      release();
      return false;
    }
  }

  private boolean holds() throws SQLException {
    try (PreparedStatement s =
        connection.prepareStatement(
            "SELECT EXISTS (SELECT 1 FROM pg_locks WHERE locktype = 'advisory'"
                + " AND pid = pg_backend_pid() AND granted"
                + " AND ((classid::bigint << 32) | objid::bigint) = ?)")) {
      s.setLong(1, LOCK_KEY);
      try (ResultSet rs = s.executeQuery()) {
        rs.next();
        return rs.getBoolean(1);
      }
    }
  }

  /** Ends the session, which releases the lock if it is held. */
  synchronized void release() {
    if (connection != null) {
      try {
        connection.close();
      } catch (SQLException e) {
        log.debug("Closing the relay leadership connection failed", e);
      }
      connection = null;
    }
  }

  @Override
  public void close() {
    release();
  }
}
