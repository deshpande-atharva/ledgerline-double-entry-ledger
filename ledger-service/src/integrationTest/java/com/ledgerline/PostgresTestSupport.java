package com.ledgerline;

import java.nio.file.Path;
import java.sql.Connection;
import java.sql.DriverManager;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.ArrayList;
import java.util.List;
import java.util.Properties;
import java.util.UUID;
import javax.sql.DataSource;
import org.flywaydb.core.Flyway;
import org.springframework.boot.builder.SpringApplicationBuilder;
import org.springframework.context.ConfigurableApplicationContext;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.testcontainers.postgresql.PostgreSQLContainer;
import org.testcontainers.utility.DockerImageName;
import org.testcontainers.utility.MountableFile;

/**
 * Base of every integration test. Starts one PostgreSQL container per test JVM, initialised with
 * the same role script as the Compose environment, and points the application at it: Flyway as the
 * owner role, the application datasource as the runtime role. Every route to a database offered
 * here passes through {@link ContainerGuard}.
 */
public abstract class PostgresTestSupport {

  protected static final String IMAGE = requiredProperty("ledgerline.postgres.image");
  protected static final String DATABASE = "ledgerline";
  protected static final String OWNER_USER = "ledgerline_owner";
  protected static final String OWNER_PASSWORD = "it-owner-password";
  protected static final String APP_USER = "ledgerline_app";
  protected static final String APP_PASSWORD = "it-app-password";

  /**
   * Lock wait limit of every owner-role connection a test opens, so a test blocked behind another
   * transaction fails with SQLSTATE 55P03 instead of hanging the build.
   */
  protected static final String OWNER_LOCK_TIMEOUT =
      System.getProperty("ledgerline.test.owner-lock-timeout", "10s");

  /**
   * Test-only keys that a subclass registers to replace the datasource URL or switch event
   * publication on. A {@code @DynamicPropertySource} of a subclass cannot replace a key this class
   * registers, so these values defer to the override keys through placeholders.
   */
  protected static final String DATASOURCE_URL_OVERRIDE = "ledgerline.test.datasource-url";

  protected static final String EVENTS_OVERRIDE = "ledgerline.test.events-enabled";

  protected static final PostgreSQLContainer POSTGRES =
      new PostgreSQLContainer(DockerImageName.parse(IMAGE))
          .withUsername("postgres")
          .withPassword("it-superuser-password")
          .withDatabaseName("postgres")
          .withEnv("LEDGERLINE_OWNER_PASSWORD", OWNER_PASSWORD)
          .withEnv("LEDGERLINE_APP_PASSWORD", APP_PASSWORD)
          .withCopyFileToContainer(
              MountableFile.forHostPath(Path.of(requiredProperty("ledgerline.postgres.init-dir"))),
              "/docker-entrypoint-initdb.d/");

  /** Encryption key id of webhook signing secrets in tests. */
  protected static final String WEBHOOK_KEY_ID = "test";

  /** A webhook encryption key generated for this test run; never written anywhere. */
  protected static final String WEBHOOK_KEY = generatedKey();

  private static String generatedKey() {
    byte[] key = new byte[32];
    new java.security.SecureRandom().nextBytes(key);
    return java.util.Base64.getEncoder().encodeToString(key);
  }

  static {
    POSTGRES.start();
    // Apply migrations through the application's own Flyway configuration once, so tests that
    // use raw connections never depend on a Spring test context having started first.
    startApplication().close();
  }

  @DynamicPropertySource
  static void databaseProperties(DynamicPropertyRegistry registry) {
    registry.add(
        "spring.datasource.url",
        () -> "${" + DATASOURCE_URL_OVERRIDE + ":" + ledgerlineJdbcUrl() + "}");
    registry.add("spring.datasource.username", () -> APP_USER);
    registry.add("spring.datasource.password", () -> APP_PASSWORD);
    registry.add("spring.datasource.hikari.minimum-idle", () -> "1");
    registry.add("spring.flyway.user", () -> OWNER_USER);
    registry.add("spring.flyway.password", () -> OWNER_PASSWORD);
    registry.add("ledgerline.payments.jobs.enabled", () -> "false");
    registry.add("ledgerline.settlement.scheduler.enabled", () -> "false");
    registry.add("ledgerline.payouts.scheduler.enabled", () -> "false");
    registry.add("ledgerline.payouts.file-directory", () -> "build/payout-files-test");
    registry.add("ledgerline.events.relay.enabled", () -> "${" + EVENTS_OVERRIDE + ":false}");
    registry.add("ledgerline.events.consumers.enabled", () -> "${" + EVENTS_OVERRIDE + ":false}");
    registry.add(
        "ledgerline.webhooks.dispatcher.enabled", () -> "${" + EVENTS_OVERRIDE + ":false}");
    registry.add("ledgerline.webhooks.active-key-id", () -> WEBHOOK_KEY_ID);
    registry.add("ledgerline.webhooks.encryption-keys." + WEBHOOK_KEY_ID, () -> WEBHOOK_KEY);
    registry.add("ledgerline.webhooks.http-allowlist", () -> "localhost,127.0.0.1");
  }

  protected static String ledgerlineJdbcUrl() {
    String url =
        "jdbc:postgresql://%s:%d/%s"
            .formatted(
                POSTGRES.getHost(),
                POSTGRES.getMappedPort(PostgreSQLContainer.POSTGRESQL_PORT),
                DATABASE);
    ContainerGuard.requireContainerUrl(url);
    return url;
  }

  protected static Connection connectAsOwner() throws SQLException {
    return ownerConnection(ledgerlineJdbcUrl());
  }

  /**
   * Records, as the database owner, an adjustment approval threshold for a ledger and currency,
   * effective now: adjustments of at most {@code thresholdMinor} that touch no protected account
   * then post without an approval.
   */
  protected static void setAdjustmentThreshold(UUID ledgerId, String currency, long thresholdMinor)
      throws SQLException {
    try (Connection owner = connectAsOwner();
        var insert =
            owner.prepareStatement(
                "INSERT INTO ledger.adjustment_thresholds"
                    + " (ledger_id, currency, adjustment_threshold_minor, reason)"
                    + " VALUES (?, ?, ?, 'test threshold')")) {
      insert.setObject(1, ledgerId);
      insert.setString(2, currency);
      insert.setLong(3, thresholdMinor);
      insert.executeUpdate();
    }
  }

  /** A JDBC URL for another database in the test container, verified like the main one. */
  protected static String containerJdbcUrl(String database) {
    String url =
        "jdbc:postgresql://%s:%d/%s"
            .formatted(
                POSTGRES.getHost(),
                POSTGRES.getMappedPort(PostgreSQLContainer.POSTGRESQL_PORT),
                database);
    ContainerGuard.requireContainerUrl(url);
    return url;
  }

  protected static Connection connectAsOwner(String database) throws SQLException {
    return ownerConnection(containerJdbcUrl(database));
  }

  private static Connection ownerConnection(String url) throws SQLException {
    Properties properties = new Properties();
    properties.setProperty("user", OWNER_USER);
    properties.setProperty("password", OWNER_PASSWORD);
    properties.setProperty("options", "-c lock_timeout=" + OWNER_LOCK_TIMEOUT);
    return DriverManager.getConnection(url, properties);
  }

  protected static Connection connectAsSuperuser(String database) throws SQLException {
    return DriverManager.getConnection(
        containerJdbcUrl(database), POSTGRES.getUsername(), POSTGRES.getPassword());
  }

  /**
   * Starts the application outside the Spring test framework, for engines such as jqwik that do not
   * run Spring's test extension. The datasource target is verified before it is returned.
   */
  protected static ConfigurableApplicationContext startApplication(String... extraArgs) {
    List<String> args = new ArrayList<>(applicationArgs(APP_USER, APP_PASSWORD));
    args.addAll(List.of(extraArgs));
    ConfigurableApplicationContext context =
        new SpringApplicationBuilder(LedgerlineApplication.class).run(args.toArray(String[]::new));
    ContainerGuard.requireContainer(context.getBean(DataSource.class));
    return context;
  }

  /**
   * Creates an empty database in the test container, set up like the main one by the role script:
   * owned by the owner role, schema {@code ledger}, and the runtime role's default privileges.
   */
  protected static void createLedgerlineDatabase(String database) throws SQLException {
    try (Connection admin = connectAsSuperuser("postgres");
        Statement statement = admin.createStatement()) {
      statement.execute("CREATE DATABASE " + database + " OWNER ledgerline_owner");
      statement.execute("REVOKE ALL ON DATABASE " + database + " FROM PUBLIC");
      statement.execute("GRANT CONNECT ON DATABASE " + database + " TO ledgerline_app");
    }
    try (Connection admin = connectAsSuperuser(database);
        Statement statement = admin.createStatement()) {
      statement.execute("REVOKE ALL ON SCHEMA public FROM PUBLIC");
      statement.execute("CREATE SCHEMA ledger AUTHORIZATION ledgerline_owner");
      statement.execute("REVOKE ALL ON SCHEMA ledger FROM PUBLIC");
      statement.execute("GRANT USAGE ON SCHEMA ledger TO ledgerline_app");
      statement.execute(
          "ALTER DEFAULT PRIVILEGES FOR ROLE ledgerline_owner IN SCHEMA ledger"
              + " GRANT SELECT, INSERT ON TABLES TO ledgerline_app");
      statement.execute(
          "ALTER DEFAULT PRIVILEGES FOR ROLE ledgerline_owner IN SCHEMA ledger"
              + " GRANT USAGE, SELECT ON SEQUENCES TO ledgerline_app");
      statement.execute(
          "ALTER ROLE ledgerline_owner IN DATABASE " + database + " SET search_path = ledger");
      statement.execute(
          "ALTER ROLE ledgerline_app IN DATABASE " + database + " SET search_path = ledger");
    }
  }

  /** Flyway for another database of the test container, migrating up to {@code target} if set. */
  protected static Flyway flywayFor(String database, String target) {
    var configuration =
        Flyway.configure()
            .dataSource(containerJdbcUrl(database), OWNER_USER, OWNER_PASSWORD)
            .schemas("ledger")
            .defaultSchema("ledger")
            .createSchemas(false)
            .cleanDisabled(true);
    if (target != null) {
      configuration.target(target);
    }
    return configuration.load();
  }

  /** Starts the application against another database of the test container. */
  protected static ConfigurableApplicationContext startApplicationOn(
      String database, String... extraArgs) {
    String url = "--spring.datasource.url=" + containerJdbcUrl(database);
    List<String> args = new ArrayList<>();
    for (String arg : applicationArgs(APP_USER, APP_PASSWORD)) {
      args.add(arg.startsWith("--spring.datasource.url=") ? url : arg);
    }
    args.addAll(List.of(extraArgs));
    ConfigurableApplicationContext context =
        new SpringApplicationBuilder(LedgerlineApplication.class).run(args.toArray(String[]::new));
    ContainerGuard.requireContainer(context.getBean(DataSource.class));
    return context;
  }

  protected static List<String> applicationArgs(String username, String password) {
    return List.of(
        "--server.port=0",
        "--spring.main.web-application-type=none",
        "--spring.datasource.url=" + ledgerlineJdbcUrl(),
        "--spring.datasource.username=" + username,
        "--spring.datasource.password=" + password,
        "--spring.datasource.hikari.minimum-idle=1",
        "--spring.flyway.user=" + OWNER_USER,
        "--spring.flyway.password=" + OWNER_PASSWORD,
        "--ledgerline.verification.schedule.enabled=false",
        "--ledgerline.holds.expiry.enabled=false",
        "--ledgerline.approvals.expiry.enabled=false",
        "--ledgerline.payments.jobs.enabled=false",
        "--ledgerline.settlement.scheduler.enabled=false",
        "--ledgerline.payouts.scheduler.enabled=false",
        "--ledgerline.payouts.file-directory=build/payout-files-test",
        "--ledgerline.events.relay.enabled=false",
        "--ledgerline.events.consumers.enabled=false",
        "--ledgerline.webhooks.dispatcher.enabled=false",
        "--ledgerline.webhooks.active-key-id=" + WEBHOOK_KEY_ID,
        "--ledgerline.webhooks.encryption-keys." + WEBHOOK_KEY_ID + "=" + WEBHOOK_KEY);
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
