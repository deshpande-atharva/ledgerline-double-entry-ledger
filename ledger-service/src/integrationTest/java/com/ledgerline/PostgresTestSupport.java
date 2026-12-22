package com.ledgerline;

import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.SQLException;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.testcontainers.postgresql.PostgreSQLContainer;
import org.testcontainers.utility.DockerImageName;
import org.testcontainers.utility.MountableFile;

/**
 * Starts one PostgreSQL container per test JVM, initialised with the same role script as the
 * Compose environment, and points the application at it: Flyway as the owner role, the application
 * datasource as the runtime role.
 */
abstract class PostgresTestSupport {

  static final String IMAGE = requiredProperty("ledgerline.postgres.image");
  static final String DATABASE = "ledgerline";
  static final String OWNER_USER = "ledgerline_owner";
  static final String OWNER_PASSWORD = "it-owner-password";
  static final String APP_USER = "ledgerline_app";
  static final String APP_PASSWORD = "it-app-password";

  static final PostgreSQLContainer POSTGRES =
      new PostgreSQLContainer(DockerImageName.parse(IMAGE))
          .withUsername("postgres")
          .withPassword("it-superuser-password")
          .withDatabaseName("postgres")
          .withEnv("LEDGERLINE_OWNER_PASSWORD", OWNER_PASSWORD)
          .withEnv("LEDGERLINE_APP_PASSWORD", APP_PASSWORD)
          .withCopyFileToContainer(
              MountableFile.forHostPath(Path.of(requiredProperty("ledgerline.postgres.init-dir"))),
              "/docker-entrypoint-initdb.d/");

  static {
    POSTGRES.start();
  }

  @DynamicPropertySource
  static void databaseProperties(DynamicPropertyRegistry registry) {
    registry.add("spring.datasource.url", PostgresTestSupport::ledgerlineJdbcUrl);
    registry.add("spring.datasource.username", () -> APP_USER);
    registry.add("spring.datasource.password", () -> APP_PASSWORD);
    registry.add("spring.flyway.user", () -> OWNER_USER);
    registry.add("spring.flyway.password", () -> OWNER_PASSWORD);
  }

  static String ledgerlineJdbcUrl() {
    return "jdbc:postgresql://%s:%d/%s"
        .formatted(
            POSTGRES.getHost(),
            POSTGRES.getMappedPort(PostgreSQLContainer.POSTGRESQL_PORT),
            DATABASE);
  }

  static Connection connectAsOwner() throws SQLException {
    return DriverManager.getConnection(ledgerlineJdbcUrl(), OWNER_USER, OWNER_PASSWORD);
  }

  private static String requiredProperty(String name) {
    String value = System.getProperty(name);
    if (value == null || value.isBlank()) {
      throw new IllegalStateException(
          "System property '" + name + "' is not set; run integration tests through Gradle");
    }
    return value;
  }
}
