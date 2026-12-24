package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatCode;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.OutboxFixture;
import com.ledgerline.PostgresTestSupport;
import java.sql.Connection;
import java.sql.SQLException;
import java.util.UUID;
import org.assertj.core.api.ThrowableAssert.ThrowingCallable;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.postgresql.util.PSQLException;

/**
 * Proves the database keeps the transactional outbox complete and its rows immutable on its own:
 * every statement runs as the schema owner with raw SQL that bypasses the application.
 */
class OutboxDatabaseIT extends PostgresTestSupport {

  private Connection connection;
  private RawLedgerSql sql;
  private UUID ledger;
  private UUID cash;
  private UUID wallet;
  private long version;

  @BeforeEach
  void createAccounts() throws SQLException {
    try (Connection setup = connectAsOwner()) {
      RawLedgerSql raw = new RawLedgerSql(setup);
      ledger = raw.ledger("USD");
      cash = raw.account(ledger, "CASH", "USD", "DEBIT", true);
      wallet = raw.account(ledger, "WALLET", "USD", "CREDIT", true);
    }
    connection = connectAsOwner();
    connection.setAutoCommit(false);
    sql = new RawLedgerSql(connection);
  }

  @AfterEach
  void close() throws SQLException {
    connection.rollback();
    connection.close();
  }

  @Test
  void aPostedTransactionWithoutItsEventFailsAtCommit() throws SQLException {
    UUID txn = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.ledger_transactions (id, ledger_id, status, effective_at,"
            + " created_by_api_key_id) VALUES (?, ?, 'POSTED', ?, ?)",
        txn,
        ledger,
        RawLedgerSql.EFFECTIVE,
        RawLedgerSql.SYSTEM_PRINCIPAL);
    balancedEntries(txn, "POSTED");
    assertSqlState(connection::commit, "LL123", "has no outbox event");
  }

  @Test
  void aPendingTransactionNeedsNoEventAndAPostedOneWithItsEventCommits() throws SQLException {
    UUID pending = sql.transaction(ledger, "PENDING");
    balancedEntries(pending, "PENDING");
    assertThatCode(connection::commit).doesNotThrowAnyException();
    UUID posted = sql.transaction(ledger, "POSTED");
    balancedEntries(posted, "POSTED");
    assertThatCode(connection::commit).doesNotThrowAnyException();
    assertThat(count("SELECT count(*) FROM ledger.outbox_events WHERE source_id = ?", pending))
        .isZero();
    assertThat(count("SELECT count(*) FROM ledger.outbox_events WHERE source_id = ?", posted))
        .isEqualTo(1);
  }

  @Test
  void aClosedPeriodWithoutItsEventFailsAtCommit() throws SQLException {
    UUID period =
        sql.period(
            ledger,
            java.time.OffsetDateTime.parse("2019-01-01T00:00:00Z"),
            java.time.OffsetDateTime.parse("2019-02-01T00:00:00Z"));
    connection.commit();
    sql.update(
        "UPDATE ledger.accounting_periods SET status = 'CLOSED', closed_at = now(),"
            + " closed_by_api_key_id = ? WHERE id = ?",
        RawLedgerSql.SYSTEM_PRINCIPAL,
        period);
    assertSqlState(connection::commit, "LL123", "has no outbox event");
  }

  @Test
  void aSecondEventForOneFactIsRejected() throws SQLException {
    UUID txn = sql.transaction(ledger, "POSTED");
    balancedEntries(txn, "POSTED");
    assertSqlState(
        () -> OutboxFixture.insert(connection, "ledger_transactions", txn, txn, ledger),
        "23505",
        "outbox_events_source_key");
  }

  @Test
  void anEventDescribingNoFactFailsAtCommit() throws SQLException {
    UUID missing = UUID.randomUUID();
    OutboxFixture.insert(connection, "ledger_transactions", missing, missing, ledger);
    assertSqlState(connection::commit, "LL124", "describes no ledger_transactions row");
  }

  @Test
  void anEventIsWrittenUnpublishedAndOnlyItsPublicationStateChangesOnce() throws SQLException {
    UUID txn = sql.transaction(ledger, "POSTED");
    balancedEntries(txn, "POSTED");
    connection.commit();
    UUID event = sql.queryUuid("SELECT id FROM ledger.outbox_events WHERE source_id = ?", txn);

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.outbox_events SET payload_json = '{}'::jsonb WHERE id = ?", event),
        "LL122",
        "only its publication state may change");
    connection.rollback();
    assertSqlState(
        () -> sql.update("UPDATE ledger.outbox_events SET topic = 'other' WHERE id = ?", event),
        "LL122",
        "only its publication state may change");
    connection.rollback();

    sql.update(
        "UPDATE ledger.outbox_events SET publish_attempts = 2, last_error = 'broker down'"
            + " WHERE id = ?",
        event);
    sql.update("UPDATE ledger.outbox_events SET published_at = now() WHERE id = ?", event);
    connection.commit();
    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.outbox_events SET published_at = now() + interval '1 second'"
                    + " WHERE id = ?",
                event),
        "LL122",
        "already published");
    connection.rollback();
    assertSqlState(
        () ->
            sql.update("UPDATE ledger.outbox_events SET publish_attempts = 1 WHERE id = ?", event),
        "LL122",
        "never decrease");
    connection.rollback();
    assertSqlState(
        () -> sql.update("DELETE FROM ledger.outbox_events WHERE id = ?", event),
        "LL120",
        "retained");
    connection.rollback();
    assertThatThrownBy(() -> sql.execute("TRUNCATE ledger.outbox_events"))
        .isInstanceOf(PSQLException.class);
  }

  @Test
  void anEventWrittenAsPublishedOrWithAMismatchedEnvelopeIsRejected() throws SQLException {
    UUID txn = sql.transaction(ledger, "POSTED");
    balancedEntries(txn, "POSTED");
    connection.commit();
    String copy =
        "INSERT INTO ledger.outbox_events (id, aggregate_type, aggregate_id, aggregate_version,"
            + " ledger_id, source_table, source_id, topic, partition_key, event_type,"
            + " schema_subject, payload_json, published_at)"
            + " SELECT ?, aggregate_type, aggregate_id, aggregate_version + 1, ledger_id,"
            + " source_table, gen_random_uuid(), topic, partition_key, event_type, schema_subject,"
            + " jsonb_set(jsonb_set(payload_json, '{envelope,event_id}', to_jsonb(?::text)),"
            + " '{envelope,aggregate_version}', to_jsonb(aggregate_version + 1)), %s"
            + " FROM ledger.outbox_events WHERE source_id = ?";
    UUID published = UUID.randomUUID();
    assertSqlState(
        () -> sql.update(copy.formatted("now()"), published, published.toString(), txn),
        "LL121",
        "written unpublished");
    connection.rollback();
    UUID mismatched = UUID.randomUUID();
    assertSqlState(
        () -> sql.update(copy.formatted("NULL"), mismatched, UUID.randomUUID().toString(), txn),
        "23514",
        "outbox_events_envelope");
  }

  private void balancedEntries(UUID txn, String status) throws SQLException {
    sql.entry(txn, ledger, cash, "USD", "DEBIT", 500, status, ++version);
    sql.entry(txn, ledger, wallet, "USD", "CREDIT", 500, status, ++version);
  }

  private long count(String query, Object parameter) throws SQLException {
    try (var statement = connection.prepareStatement(query)) {
      statement.setObject(1, parameter);
      try (var rs = statement.executeQuery()) {
        rs.next();
        return rs.getLong(1);
      }
    }
  }

  private static void assertSqlState(ThrowingCallable call, String sqlState, String messagePart) {
    assertThatThrownBy(call)
        .isInstanceOfSatisfying(
            PSQLException.class,
            e -> {
              assertThat(e.getSQLState()).isEqualTo(sqlState);
              assertThat(e.getMessage()).contains(messagePart);
            });
  }
}
