package com.ledgerline.ledger;

import static com.ledgerline.ledger.RawLedgerSql.SYSTEM_PRINCIPAL;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.PostgresTestSupport;
import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.Locale;
import java.util.UUID;
import org.flywaydb.core.api.FlywayException;
import org.junit.jupiter.api.Test;

/**
 * The processor-integration backfill on existing data: one integration per processor code, with the
 * processors' base URL and the code as secret reference; a disabled integration for callbacks
 * stored under a code no processor uses; and a refusal to upgrade when processors sharing a code
 * disagree on the base URL.
 */
class ProcessorIntegrationsUpgradeIT extends PostgresTestSupport {

  private static final String BEFORE = "20";

  @Test
  void processorsAndCallbacksAreAttributedToOneIntegrationPerCode() throws SQLException {
    String database = database();
    createLedgerlineDatabase(database);
    flywayFor(database, BEFORE).migrate();
    try (Connection connection = connectAsOwner(database)) {
      connection.setAutoCommit(false);
      RawLedgerSql sql = new RawLedgerSql(connection);
      processor(sql, sql.ledger("USD"), "SIM-A", "http://sim-a.example:8090");
      processor(sql, sql.ledger("USD"), "SIM-A", "http://sim-a.example:8090");
      processor(sql, sql.ledger("USD"), "SIM-B", "http://sim-b.example:8090");
      callback(sql, "SIM-A");
      callback(sql, "GHOST");
      connection.commit();
    }

    flywayFor(database, null).migrate();

    assertThat(
            rows(
                database,
                "SELECT code || ' ' || base_url || ' ' || callback_secret_ref || ' ' || enabled"
                    + " FROM ledger.processor_integrations ORDER BY code"))
        .isEqualTo(
            "GHOST http://unconfigured.invalid GHOST false\n"
                + "SIM-A http://sim-a.example:8090 SIM-A true\n"
                + "SIM-B http://sim-b.example:8090 SIM-B true\n");
    assertThat(
            rows(
                database,
                "SELECT count(*) FROM ledger.processors p JOIN ledger.processor_integrations i"
                    + " ON i.id = p.integration_id AND i.code = p.code"))
        .isEqualTo("3\n");
    assertThat(
            rows(
                database,
                "SELECT c.processor_code || ' ' || i.code FROM ledger.processor_callbacks c"
                    + " JOIN ledger.processor_integrations i ON i.id = c.integration_id"
                    + " ORDER BY 1"))
        .isEqualTo("GHOST GHOST\nSIM-A SIM-A\n");
  }

  @Test
  void processorsSharingACodeWithDifferentBaseUrlsStopTheUpgrade() throws SQLException {
    String database = database();
    createLedgerlineDatabase(database);
    flywayFor(database, BEFORE).migrate();
    try (Connection connection = connectAsOwner(database)) {
      connection.setAutoCommit(false);
      RawLedgerSql sql = new RawLedgerSql(connection);
      processor(sql, sql.ledger("USD"), "SIM-A", "http://one.example");
      processor(sql, sql.ledger("USD"), "SIM-A", "http://two.example");
      connection.commit();
    }

    assertThatThrownBy(() -> flywayFor(database, null).migrate())
        .isInstanceOf(FlywayException.class)
        .hasMessageContaining("processors sharing a code have different base URLs: SIM-A");
    assertThat(flywayFor(database, null).info().current().getVersion().getVersion())
        .isEqualTo(BEFORE);
  }

  private static String database() {
    return "ledgerline_upgrade_"
        + UUID.randomUUID().toString().substring(0, 8).toLowerCase(Locale.ROOT);
  }

  private static void processor(RawLedgerSql sql, UUID ledger, String code, String baseUrl)
      throws SQLException {
    UUID receivable = sql.account(ledger, "RECEIVABLE_" + code, "USD", "DEBIT", true);
    sql.update(
        "INSERT INTO ledger.processors (id, ledger_id, code, base_url, currency,"
            + " receivable_account_id, priority, enabled, created_by_api_key_id)"
            + " VALUES (?, ?, ?, ?, 'USD', ?, 0, true, ?)",
        UUID.randomUUID(),
        ledger,
        code,
        baseUrl,
        receivable,
        SYSTEM_PRINCIPAL);
  }

  private static void callback(RawLedgerSql sql, String code) throws SQLException {
    sql.update(
        "INSERT INTO ledger.processor_callbacks (id, processor_code, processor_event_id,"
            + " signature_verified, raw_body, status) VALUES (?, ?, ?, true, '{}', 'PENDING')",
        UUID.randomUUID(),
        code,
        "evt_" + UUID.randomUUID());
  }

  private static String rows(String database, String query) throws SQLException {
    StringBuilder out = new StringBuilder();
    try (Connection connection = connectAsOwner(database);
        Statement statement = connection.createStatement();
        ResultSet rs = statement.executeQuery(query)) {
      while (rs.next()) {
        out.append(rs.getString(1)).append('\n');
      }
    }
    return out.toString();
  }
}
