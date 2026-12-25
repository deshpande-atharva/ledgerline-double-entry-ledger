package com.ledgerline;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ledger.application.BalanceRebuildService;
import com.ledgerline.ledger.application.PeriodService;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import com.ledgerline.webhooks.application.WebhookAdminService;
import com.ledgerline.webhooks.domain.DeliveryStatus;
import java.io.IOException;
import java.net.URISyntaxException;
import java.net.URL;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.Instant;
import java.time.YearMonth;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.List;
import java.util.Locale;
import java.util.UUID;
import java.util.stream.Stream;
import org.flywaydb.core.Flyway;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.MethodSource;
import org.springframework.context.ConfigurableApplicationContext;
import org.testcontainers.containers.Container.ExecResult;
import org.testcontainers.utility.MountableFile;

/**
 * Upgrade-path harness. Each fixture under {@code upgrade/} is a database recorded at the latest
 * migration of an earlier release, populated through the public API by representative flows
 * (postings, reversals, adjustments, holds, a closed period, FX, card and wallet payments, refunds
 * and callbacks). Every fixture is restored into its own database, migrated to the latest version
 * and then verified: every ledger passes the invariant verifier, balances rebuild without drift,
 * and the upgraded ledgers accept new postings.
 */
class UpgradePathIT extends PostgresTestSupport {

  static Stream<String> fixtures() throws IOException, URISyntaxException {
    URL directory = UpgradePathIT.class.getClassLoader().getResource("upgrade");
    assertThat(directory).as("upgrade fixtures on the test classpath").isNotNull();
    try (Stream<Path> files = Files.list(Path.of(directory.toURI()))) {
      List<String> names =
          files
              .map(path -> path.getFileName().toString())
              .filter(name -> name.matches("V\\d+\\.sql"))
              .sorted()
              .toList();
      assertThat(names).isNotEmpty();
      return names.stream();
    }
  }

  @ParameterizedTest
  @MethodSource("fixtures")
  void populatedDatabaseUpgradesToTheLatestVersionAndVerifiesClean(String fixture)
      throws Exception {
    String database =
        "ledgerline_upgrade_"
            + UUID.randomUUID().toString().substring(0, 8).toLowerCase(Locale.ROOT);
    createDatabase(database);
    restore(database, fixture);

    Flyway flyway = flyway(database);
    String recorded = fixture.substring(1, fixture.indexOf('.'));
    assertThat(flyway.info().current().getVersion().getVersion()).isEqualTo(recorded);
    flyway.migrate();
    assertThat(flyway.info().pending()).isEmpty();

    List<UUID> ledgers = ids(database, "SELECT id FROM ledger.ledgers ORDER BY id");
    assertThat(ledgers).isNotEmpty();
    try (ConfigurableApplicationContext context =
        startApplicationOn(database, "--ledgerline.webhooks.http-allowlist=127.0.0.1")) {
      VerificationService verifier = context.getBean(VerificationService.class);
      BalanceRebuildService rebuilds = context.getBean(BalanceRebuildService.class);
      for (UUID ledger : ledgers) {
        assertClean(verifier, ledger);
        assertThat(rebuilds.verify(LedgerId.of(ledger), TestPrincipals.SYSTEM).differences())
            .isEmpty();
      }

      UUID ledger = ledgers.getFirst();
      openCurrentPeriodIfMissing(context.getBean(PeriodService.class), database, ledger);
      context
          .getBean(PostingService.class)
          .post(
              TestPrincipals.SYSTEM,
              new PostingCommand(
                  LedgerId.of(ledger),
                  "after upgrade",
                  null,
                  List.of(
                      EntryLine.debit(account(database, ledger, "BANK_CASH"), usd(1_00)),
                      EntryLine.credit(account(database, ledger, "CUSTOMER_WALLETS"), usd(1_00)))));
      assertClean(verifier, ledger);

      List<UUID> merchants = ids(database, "SELECT id FROM ledger.merchants ORDER BY id");
      assertThat(merchants).as("merchants recorded before the upgrade").isNotEmpty();
      WebhookAdminService webhooks = context.getBean(WebhookAdminService.class);
      UUID endpointId =
          webhooks
              .createEndpoint(
                  TestPrincipals.SYSTEM_KEY_ID,
                  "upgrade-" + UUID.randomUUID(),
                  new byte[32],
                  merchants.getFirst(),
                  "http://127.0.0.1:9/hooks",
                  List.of("payment.captured"),
                  created ->
                      new WebhookAdminService.Rendered(
                          201,
                          "/v1/webhook-endpoints/" + created.endpoint().id(),
                          created.endpoint().id(),
                          "{}"))
              .result()
              .orElseThrow()
              .endpoint()
              .id();
      assertThat(webhooks.sendTest(endpointId).status()).isEqualTo(DeliveryStatus.PENDING);
    }
  }

  private static void assertClean(VerificationService verifier, UUID ledger) {
    VerificationRun run =
        verifier.run(LedgerId.of(ledger), VerificationRun.Trigger.ON_DEMAND, null);
    assertThat(run.violations()).as("violations in ledger " + ledger).isEmpty();
    assertThat(run.status()).isEqualTo(VerificationRun.Status.PASSED);
  }

  private static Money usd(long minor) {
    return Money.of(minor, CurrencyCode.of("USD"));
  }

  private static void openCurrentPeriodIfMissing(
      PeriodService periods, String database, UUID ledger) throws SQLException {
    List<UUID> covering =
        ids(
            database,
            "SELECT id FROM ledger.accounting_periods WHERE ledger_id = '"
                + ledger
                + "' AND status = 'OPEN' AND starts_at <= now() AND now() < ends_at");
    if (covering.isEmpty()) {
      YearMonth month = YearMonth.now(ZoneOffset.UTC);
      Instant start = month.atDay(1).atStartOfDay(ZoneOffset.UTC).toInstant();
      Instant end = month.plusMonths(1).atDay(1).atStartOfDay(ZoneOffset.UTC).toInstant();
      periods.open(LedgerId.of(ledger), start, end);
    }
  }

  private static AccountId account(String database, UUID ledger, String code) throws SQLException {
    try (Connection connection = connectAsOwner(database);
        PreparedStatement statement =
            connection.prepareStatement(
                "SELECT id FROM ledger.accounts WHERE ledger_id = ? AND code = ?")) {
      statement.setObject(1, ledger);
      statement.setString(2, code);
      try (ResultSet rs = statement.executeQuery()) {
        assertThat(rs.next()).as("account " + code).isTrue();
        return AccountId.of(rs.getObject(1, UUID.class));
      }
    }
  }

  private static List<UUID> ids(String database, String query) throws SQLException {
    try (Connection connection = connectAsOwner(database);
        Statement statement = connection.createStatement();
        ResultSet rs = statement.executeQuery(query)) {
      List<UUID> ids = new ArrayList<>();
      while (rs.next()) {
        ids.add(rs.getObject(1, UUID.class));
      }
      return ids;
    }
  }

  private static void createDatabase(String database) throws SQLException {
    try (Connection admin = connectAsSuperuser("postgres");
        Statement statement = admin.createStatement()) {
      statement.execute(
          "CREATE DATABASE " + database + " OWNER ledgerline_owner TEMPLATE template0");
      statement.execute("REVOKE ALL ON DATABASE " + database + " FROM PUBLIC");
      statement.execute("GRANT CONNECT ON DATABASE " + database + " TO ledgerline_app");
      statement.execute(
          "ALTER ROLE ledgerline_owner IN DATABASE " + database + " SET search_path = ledger");
      statement.execute(
          "ALTER ROLE ledgerline_app IN DATABASE " + database + " SET search_path = ledger");
    }
  }

  private static void restore(String database, String fixture)
      throws IOException, InterruptedException {
    String target = "/tmp/" + database + ".sql";
    POSTGRES.copyFileToContainer(MountableFile.forClasspathResource("upgrade/" + fixture), target);
    ExecResult result =
        POSTGRES.execInContainer(
            "psql",
            "--username",
            POSTGRES.getUsername(),
            "--dbname",
            database,
            "--quiet",
            "--no-psqlrc",
            "--set",
            "ON_ERROR_STOP=1",
            "--file",
            target);
    assertThat(result.getExitCode()).as(result.getStderr()).isZero();
  }

  private static Flyway flyway(String database) {
    return Flyway.configure()
        .dataSource(containerJdbcUrl(database), OWNER_USER, OWNER_PASSWORD)
        .schemas("ledger")
        .defaultSchema("ledger")
        .createSchemas(false)
        .cleanDisabled(true)
        .load();
  }
}
