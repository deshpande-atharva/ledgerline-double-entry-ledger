package com.ledgerline;

import java.net.URI;
import java.sql.Connection;
import java.sql.SQLException;
import java.util.Set;
import javax.sql.DataSource;
import org.testcontainers.postgresql.PostgreSQLContainer;

/**
 * Fails fast if a test is about to talk to any database other than the Testcontainers instance, in
 * particular a PostgreSQL server running on this machine or the Compose environment.
 */
final class ContainerGuard {

  private static final Set<Integer> FORBIDDEN_HOST_PORTS = Set.of(5432, 55432);

  private ContainerGuard() {}

  static void requireContainerUrl(String jdbcUrl) {
    URI uri = URI.create(jdbcUrl.substring("jdbc:".length()));
    String expectedHost = PostgresTestSupport.POSTGRES.getHost();
    int expectedPort =
        PostgresTestSupport.POSTGRES.getMappedPort(PostgreSQLContainer.POSTGRESQL_PORT);
    if (FORBIDDEN_HOST_PORTS.contains(uri.getPort())
        || !expectedHost.equals(uri.getHost())
        || expectedPort != uri.getPort()) {
      throw new IllegalStateException(
          "Refusing to run against %s: integration tests must use the Testcontainers database at %s:%d"
              .formatted(jdbcUrl, expectedHost, expectedPort));
    }
  }

  static void requireContainer(DataSource dataSource) {
    try (Connection connection = dataSource.getConnection()) {
      requireContainerUrl(connection.getMetaData().getURL());
    } catch (SQLException e) {
      throw new IllegalStateException("Could not verify the test datasource target", e);
    }
  }
}
