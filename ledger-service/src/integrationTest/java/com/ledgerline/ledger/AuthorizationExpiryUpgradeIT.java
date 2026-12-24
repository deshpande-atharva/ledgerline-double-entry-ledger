package com.ledgerline.ledger;

import static com.ledgerline.ledger.RawLedgerSql.EFFECTIVE;
import static com.ledgerline.ledger.RawLedgerSql.SYSTEM_PRINCIPAL;
import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.PostgresTestSupport;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.OffsetDateTime;
import java.time.temporal.ChronoUnit;
import java.util.Locale;
import java.util.UUID;
import org.flywaydb.core.Flyway;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Test;

/**
 * Migrates a separate database holding payments and holds recorded under the previous schema to the
 * latest version, proving the authorization-expiry backfills run on existing data: holds of
 * payments become payment-owned, authorized payments get their expiry, and a wallet payment whose
 * hold had already expired expires with it.
 */
class AuthorizationExpiryUpgradeIT extends PostgresTestSupport {

  private static final String DATABASE =
      "ledgerline_upgrade_" + UUID.randomUUID().toString().substring(0, 8).toLowerCase(Locale.ROOT);

  private static String url;
  private static UUID ledger;
  private static UUID wallet;
  private static UUID payable;
  private static UUID receivable;
  private static UUID feeRevenue;
  private static UUID merchant;
  private static UUID processor;
  private static long version;

  private static UUID standaloneHold;
  private static UUID authorizedWallet;
  private static UUID walletOverExpiredHold;
  private static UUID canceledWallet;
  private static UUID authorizedCard;
  private static UUID capturedCard;
  private static UUID failedCard;
  private static UUID createdCard;

  @BeforeAll
  static void migratePopulatedDatabase() throws SQLException {
    createDatabase();
    flyway("19").migrate();
    try (Connection connection = connect()) {
      connection.setAutoCommit(false);
      RawLedgerSql sql = new RawLedgerSql(connection);
      parties(sql);
      connection.commit();
      standaloneHold = hold(sql, 300);
      authorizedWallet = walletPayment(sql, 400);
      walletOverExpiredHold = walletPayment(sql, 500);
      closeHold(sql, holdOf(connection, walletOverExpiredHold), "EXPIRED");
      canceledWallet = walletPayment(sql, 600);
      closeHold(sql, holdOf(connection, canceledWallet), "RELEASED");
      move(sql, canceledWallet, "CANCELED", null);
      authorizedCard = authorizedCard(sql, 700);
      capturedCard = authorizedCard(sql, 800);
      move(sql, capturedCard, "CAPTURING", null);
      sql.update(
          "UPDATE ledger.payment_intents SET status = 'CAPTURED', captured_amount_minor = 800,"
              + " fee_minor = 0, fee_account_id = ?, capture_transaction_id = ?,"
              + " version = version + 1 WHERE id = ?",
          feeRevenue,
          capturePosting(sql, 800),
          capturedCard);
      failedCard = cardPayment(sql, 900);
      move(sql, failedCard, "AUTHORIZING", "processor_id = '" + processor + "'");
      move(sql, failedCard, "FAILED", "failure_code = 'DECLINED_BY_RULE'");
      createdCard = cardPayment(sql, 950);
      connection.commit();
    }
    flyway(null).migrate();
  }

  @Test
  void theDatabaseReachesTheLatestVersion() {
    assertThat(flyway(null).info().pending()).isEmpty();
  }

  @Test
  void holdsOfPaymentsBecomePaymentOwnedAndOtherHoldsDoNot() throws SQLException {
    assertThat(text("SELECT managed_by FROM ledger.holds WHERE id = ?", standaloneHold)).isNull();
    for (UUID payment : new UUID[] {authorizedWallet, walletOverExpiredHold, canceledWallet}) {
      assertThat(
              text(
                  "SELECT h.managed_by FROM ledger.holds h"
                      + " JOIN ledger.payment_intents p ON p.hold_id = h.id WHERE p.id = ?",
                  payment))
          .isEqualTo("PAYMENTS");
    }
  }

  @Test
  void walletPaymentsTakeTheirHoldsExpiryAndFollowAnExpiredHold() throws SQLException {
    for (UUID payment : new UUID[] {authorizedWallet, walletOverExpiredHold, canceledWallet}) {
      assertThat(
              bool(
                  "SELECT p.authorization_expires_at = h.expires_at FROM ledger.payment_intents p"
                      + " JOIN ledger.holds h ON h.id = p.hold_id WHERE p.id = ?",
                  payment))
          .isTrue();
    }
    assertThat(status(authorizedWallet)).isEqualTo("AUTHORIZED");
    assertThat(status(canceledWallet)).isEqualTo("CANCELED");
    assertThat(status(walletOverExpiredHold)).isEqualTo("EXPIRED");
    assertThat(
            text(
                "SELECT cause FROM ledger.payment_events WHERE payment_id = ?"
                    + " AND to_status = 'EXPIRED'",
                walletOverExpiredHold))
        .isEqualTo("HOLD_EXPIRED");
  }

  @Test
  void cardPaymentsPastAuthorizationGetTheDefaultValidityAndOthersNone() throws SQLException {
    for (UUID payment : new UUID[] {authorizedCard, capturedCard}) {
      OffsetDateTime expiry =
          timestamp(
              "SELECT authorization_expires_at FROM ledger.payment_intents WHERE id = ?", payment);
      assertThat(expiry).isNotNull();
      assertThat(ChronoUnit.HOURS.between(OffsetDateTime.now(), expiry)).isBetween(167L, 168L);
    }
    for (UUID payment : new UUID[] {failedCard, createdCard}) {
      assertThat(
              timestamp(
                  "SELECT authorization_expires_at FROM ledger.payment_intents WHERE id = ?",
                  payment))
          .isNull();
    }
  }

  private static void createDatabase() throws SQLException {
    try (Connection admin = connectAsSuperuser("postgres");
        Statement statement = admin.createStatement()) {
      statement.execute("CREATE DATABASE " + DATABASE + " OWNER ledgerline_owner");
      statement.execute("REVOKE ALL ON DATABASE " + DATABASE + " FROM PUBLIC");
      statement.execute("GRANT CONNECT ON DATABASE " + DATABASE + " TO ledgerline_app");
    }
    try (Connection admin = connectAsSuperuser(DATABASE);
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
          "ALTER ROLE ledgerline_owner IN DATABASE " + DATABASE + " SET search_path = ledger");
      statement.execute(
          "ALTER ROLE ledgerline_app IN DATABASE " + DATABASE + " SET search_path = ledger");
    }
    url = containerJdbcUrl(DATABASE);
  }

  private static Flyway flyway(String target) {
    var configuration =
        Flyway.configure()
            .dataSource(url, OWNER_USER, OWNER_PASSWORD)
            .schemas("ledger")
            .defaultSchema("ledger")
            .createSchemas(false)
            .cleanDisabled(true);
    if (target != null) {
      configuration.target(target);
    }
    return configuration.load();
  }

  private static Connection connect() throws SQLException {
    return connectAsOwner(DATABASE);
  }

  private static void parties(RawLedgerSql sql) throws SQLException {
    ledger = sql.ledger("USD");
    wallet = sql.account(ledger, "WALLET", "USD", "CREDIT", true);
    payable = sql.account(ledger, "MERCHANT_PAYABLE", "USD", "CREDIT", true);
    receivable = sql.account(ledger, "RECEIVABLE", "USD", "DEBIT", true);
    feeRevenue = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency,"
            + " allow_negative, system_role)"
            + " VALUES (?, ?, 'FEES', 'Fees', 'REVENUE', 'CREDIT', 'USD', true, 'FEE_REVENUE')",
        feeRevenue,
        ledger);
    sql.update(
        "INSERT INTO ledger.account_balances (account_id, normal_balance, allow_negative)"
            + " VALUES (?, 'CREDIT', true)",
        feeRevenue);
    merchant = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.merchants (id, ledger_id, code, name, currency, payable_account_id,"
            + " fee_bps, fee_fixed_minor, created_by_api_key_id)"
            + " VALUES (?, ?, 'M-UPGRADE', 'Merchant', 'USD', ?, 300, 0, ?)",
        merchant,
        ledger,
        payable,
        SYSTEM_PRINCIPAL);
    processor = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.processors (id, ledger_id, code, base_url, currency,"
            + " receivable_account_id, priority, enabled, created_by_api_key_id)"
            + " VALUES (?, ?, 'SIM-A', 'http://localhost:1', 'USD', ?, 0, true, ?)",
        processor,
        ledger,
        receivable,
        SYSTEM_PRINCIPAL);
  }

  private static UUID hold(RawLedgerSql sql, long amount) throws SQLException {
    UUID authorization = sql.transaction(ledger, "PENDING", "HOLD_AUTHORIZATION", null, EFFECTIVE);
    sql.entry(authorization, ledger, wallet, "USD", "DEBIT", amount, "PENDING", ++version);
    sql.entry(authorization, ledger, payable, "USD", "CREDIT", amount, "PENDING", ++version);
    UUID id = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.holds (id, ledger_id, authorization_transaction_id, source_account_id,"
            + " destination_account_id, currency, authorized_amount_minor, state, expires_at,"
            + " created_by_api_key_id)"
            + " VALUES (?, ?, ?, ?, ?, 'USD', ?, 'AUTHORIZED', ?, ?)",
        id,
        ledger,
        authorization,
        wallet,
        payable,
        amount,
        RawLedgerSql.OPEN_UNTIL,
        SYSTEM_PRINCIPAL);
    return id;
  }

  private static UUID walletPayment(RawLedgerSql sql, long amount) throws SQLException {
    UUID hold = hold(sql, amount);
    UUID id = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.payment_intents (id, ledger_id, merchant_id, method, amount_minor,"
            + " currency, capture_mode, wallet_account_id, status, fee_bps, fee_fixed_minor,"
            + " created_by_api_key_id)"
            + " VALUES (?, ?, ?, 'WALLET', ?, 'USD', 'MANUAL', ?, 'CREATED', 300, 0, ?)",
        id,
        ledger,
        merchant,
        amount,
        wallet,
        SYSTEM_PRINCIPAL);
    move(sql, id, "AUTHORIZED", "hold_id = '" + hold + "'");
    return id;
  }

  private static void closeHold(RawLedgerSql sql, UUID hold, String state) throws SQLException {
    sql.execute(
        "SELECT count(*) FROM ledger.archive_hold_authorization("
            + "(SELECT authorization_transaction_id FROM ledger.holds WHERE id = ?))",
        hold);
    sql.update(
        "UPDATE ledger.holds SET state = ?, closed_at = now(), closed_by_api_key_id = ?"
            + " WHERE id = ?",
        state,
        SYSTEM_PRINCIPAL,
        hold);
  }

  private static UUID cardPayment(RawLedgerSql sql, long amount) throws SQLException {
    UUID id = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.payment_intents (id, ledger_id, merchant_id, method, amount_minor,"
            + " currency, capture_mode, card_token, status, fee_bps, fee_fixed_minor,"
            + " created_by_api_key_id)"
            + " VALUES (?, ?, ?, 'CARD', ?, 'USD', 'MANUAL', 'tok_visa_ok', 'CREATED', 300, 0, ?)",
        id,
        ledger,
        merchant,
        amount,
        SYSTEM_PRINCIPAL);
    return id;
  }

  private static UUID authorizedCard(RawLedgerSql sql, long amount) throws SQLException {
    UUID id = cardPayment(sql, amount);
    move(sql, id, "AUTHORIZING", "processor_id = '" + processor + "'");
    move(sql, id, "AUTHORIZED", "processor_reference = 'auth-" + id + "'");
    return id;
  }

  private static UUID capturePosting(RawLedgerSql sql, long gross) throws SQLException {
    UUID txn = sql.transaction(ledger, "POSTED", "PAYMENT_CAPTURE", null, EFFECTIVE);
    sql.entry(txn, ledger, receivable, "USD", "DEBIT", gross, "POSTED", ++version);
    sql.entry(txn, ledger, payable, "USD", "CREDIT", gross, "POSTED", ++version);
    return txn;
  }

  private static void move(RawLedgerSql sql, UUID payment, String status, String alsoSet)
      throws SQLException {
    sql.update(
        "UPDATE ledger.payment_intents SET status = ?, version = version + 1"
            + (alsoSet == null ? "" : ", " + alsoSet)
            + " WHERE id = ?",
        status,
        payment);
  }

  private static UUID holdOf(Connection connection, UUID payment) throws SQLException {
    try (PreparedStatement statement =
        connection.prepareStatement("SELECT hold_id FROM ledger.payment_intents WHERE id = ?")) {
      statement.setObject(1, payment);
      try (ResultSet rs = statement.executeQuery()) {
        rs.next();
        return rs.getObject(1, UUID.class);
      }
    }
  }

  private static String status(UUID payment) throws SQLException {
    return text("SELECT status FROM ledger.payment_intents WHERE id = ?", payment);
  }

  private static String text(String query, UUID parameter) throws SQLException {
    return single(query, parameter, String.class);
  }

  private static Boolean bool(String query, UUID parameter) throws SQLException {
    return single(query, parameter, Boolean.class);
  }

  private static OffsetDateTime timestamp(String query, UUID parameter) throws SQLException {
    return single(query, parameter, OffsetDateTime.class);
  }

  private static <T> T single(String query, UUID parameter, Class<T> type) throws SQLException {
    try (Connection connection = connect();
        PreparedStatement statement = connection.prepareStatement(query)) {
      statement.setObject(1, parameter);
      try (ResultSet rs = statement.executeQuery()) {
        assertThat(rs.next()).as(query).isTrue();
        return rs.getObject(1, type);
      }
    }
  }
}
