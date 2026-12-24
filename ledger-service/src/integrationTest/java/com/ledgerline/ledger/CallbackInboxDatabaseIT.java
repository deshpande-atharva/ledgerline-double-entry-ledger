package com.ledgerline.ledger;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatCode;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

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
 * The processor callback inbox enforces its own lifecycle, as the owner role, bypassing Java: one
 * effective row per processor and event, deliveries immutable, settled rows frozen, nothing
 * deleted.
 */
class CallbackInboxDatabaseIT extends PostgresTestSupport {

  private Connection connection;
  private RawLedgerSql sql;

  @BeforeEach
  void open() throws SQLException {
    connection = connectAsOwner();
    connection.setAutoCommit(false);
    sql = new RawLedgerSql(connection);
    sql.update(
        "INSERT INTO ledger.processor_integrations (id, code, base_url, callback_secret_ref,"
            + " enabled, created_by_api_key_id) VALUES (?, 'SIM-A', 'http://localhost:1', 'SIM-A',"
            + " true, ?) ON CONFLICT (code) DO NOTHING",
        UUID.randomUUID(),
        RawLedgerSql.SYSTEM_PRINCIPAL);
  }

  @AfterEach
  void close() throws SQLException {
    connection.rollback();
    connection.close();
  }

  private UUID received(String event, String status) throws SQLException {
    UUID id = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.processor_callbacks (id, processor_code, integration_id, processor_event_id,"
            + " signature_verified, raw_body, status, processed_at)"
            + " VALUES (?, 'SIM-A', (SELECT id FROM ledger.processor_integrations WHERE code = 'SIM-A'), ?, true, '{}', ?, CASE WHEN ? = 'PENDING' THEN NULL"
            + " ELSE now() END)",
        id,
        event,
        status,
        status);
    return id;
  }

  private static String event() {
    return "evt_" + UUID.randomUUID();
  }

  @Test
  void anEventHasOneEffectiveRowAndAnyNumberOfDuplicates() throws SQLException {
    String event = event();
    received(event, "PENDING");
    received(event, "DUPLICATE");
    received(event, "DUPLICATE");

    assertSqlState(() -> received(event, "PENDING"), "23505", "processor_callbacks_event_key");
  }

  @Test
  void callbacksAreReceivedPendingOrDuplicateOnly() {
    assertSqlState(() -> received(event(), "APPLIED"), "LL112", "received PENDING or DUPLICATE");
  }

  @Test
  void anUnverifiedSignatureCannotBeStored() {
    assertSqlState(
        () ->
            sql.update(
                "INSERT INTO ledger.processor_callbacks (id, processor_code, integration_id, processor_event_id,"
                    + " signature_verified, raw_body, status) VALUES (?, 'SIM-A', (SELECT id FROM ledger.processor_integrations WHERE code = 'SIM-A'), ?, false, '{}',"
                    + " 'PENDING')",
                UUID.randomUUID(),
                event()),
        "23514",
        "processor_callbacks_signature_verified");
  }

  @Test
  void theDeliveryIsImmutable() throws SQLException {
    UUID id = received(event(), "PENDING");

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.processor_callbacks SET raw_body = '{\"x\":1}' WHERE id = ?", id),
        "LL112",
        "immutable");
  }

  private UUID settledNoOp() throws SQLException {
    UUID id = received(event(), "PENDING");
    sql.update(
        "UPDATE ledger.processor_callbacks SET status = 'NO_OP', processed_at = now()"
            + " WHERE id = ?",
        id);
    return id;
  }

  @Test
  void aSettledCallbackIsFrozen() throws SQLException {
    UUID id = settledNoOp();

    assertSqlState(
        () -> sql.update("UPDATE ledger.processor_callbacks SET note = 'x' WHERE id = ?", id),
        "LL112",
        "settled as NO_OP");
  }

  @Test
  void aSettledCallbackNeverChangesItsStatus() throws SQLException {
    UUID id = settledNoOp();

    assertSqlState(
        () ->
            sql.update("UPDATE ledger.processor_callbacks SET status = 'APPLIED' WHERE id = ?", id),
        "LL112",
        "may not move from NO_OP to APPLIED");
  }

  @Test
  void anUnmatchedCallbackMayStillBeMatchedLater() throws SQLException {
    UUID id = received(event(), "PENDING");
    sql.update(
        "UPDATE ledger.processor_callbacks SET status = 'UNMATCHED', processed_at = now(),"
            + " next_retry_at = now() WHERE id = ?",
        id);
    sql.update(
        "UPDATE ledger.processor_callbacks SET processing_attempts = 2, next_retry_at = NULL"
            + " WHERE id = ?",
        id);

    assertThatCode(() ->
            sql.update(
                "UPDATE ledger.processor_callbacks SET status = 'CONFLICT' WHERE id = ?", id))
        .doesNotThrowAnyException();
  }

  @Test
  void aDuplicateNeverChanges() throws SQLException {
    String event = event();
    received(event, "PENDING");
    UUID duplicate = received(event, "DUPLICATE");

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.processor_callbacks SET status = 'APPLIED' WHERE id = ?", duplicate),
        "LL112",
        "may not move from DUPLICATE");
  }

  @Test
  void processedAtMarksEveryStateButPending() {
    assertSqlState(
        () ->
            sql.update(
                "INSERT INTO ledger.processor_callbacks (id, processor_code, integration_id, processor_event_id,"
                    + " signature_verified, raw_body, status) VALUES (?, 'SIM-A', (SELECT id FROM ledger.processor_integrations WHERE code = 'SIM-A'), ?, true, '{}',"
                    + " 'DUPLICATE')",
                UUID.randomUUID(),
                event()),
        "23514",
        "processor_callbacks_processed");
  }

  @Test
  void callbacksAreNeverDeleted() throws SQLException {
    UUID id = received(event(), "PENDING");

    assertSqlState(
        () -> sql.update("DELETE FROM ledger.processor_callbacks WHERE id = ?", id),
        "LL112",
        "retained");
  }

  @Test
  void callbacksAreNeverTruncated() throws SQLException {
    connection.rollback();
    connection.setAutoCommit(true);
    assertSqlState(() -> sql.execute("TRUNCATE ledger.processor_callbacks"), "LL012", "");
    assertThat(connection.getAutoCommit()).isTrue();
    connection.setAutoCommit(false);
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
