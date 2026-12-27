package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.reconciliation.domain.RuleSet;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.postgresql.util.PSQLException;
import tools.jackson.databind.JsonNode;

/**
 * Proves the database enforces reconciliation on its own: one bank statement is reconciled through
 * the application, then every tampering statement runs as the schema owner using raw SQL.
 */
class ReconciliationDatabaseIT extends ReconciliationTestSupport {

  private static final String RD_A = "RD-A";

  private Setup setup;
  private UUID capture;
  private UUID file;
  private UUID depositLine;
  private UUID openBreak;

  @BeforeEach
  void reconcileOneStatement() {
    setup = setUp(RD_A, SIM_A, "USD", 0, "0");
    capture = captureTransaction(capturedCard(setup, "25.00", "USD"));
    settle(RD_A, setup.ledgerId(), "USD", List.of(capture));
    LocalDate date = settlementDateOf(List.of(capture));
    long net =
        Long.parseLong(
            text(
                "SELECT net_minor::text FROM ledger.settlement_batches WHERE ledger_id = ?",
                setup.ledgerId()));
    String ref = "RD" + setup.ledgerId().toString().substring(0, 8);
    JsonNode uploaded =
        uploaded(
            setup.ledgerId(),
            "BANK_STATEMENT",
            BANK,
            statement(
                "USD",
                date,
                0,
                List.of(
                    date + "," + ref + "-1,SETTLEMENT," + net + "," + depositReference(RD_A, date),
                    date + "," + ref + "-2,SERVICE ACCOUNT FEE,-500,FEE",
                    date + "," + ref + "-3,UNKNOWN CREDIT,700,")));
    assertThat(uploaded.path("status").asString()).as(uploaded.toString()).isEqualTo("RECONCILED");
    file = fileId(uploaded);
    depositLine =
        UUID.fromString(
            text(
                "SELECT id::text FROM ledger.bank_statement_lines WHERE file_id = ?"
                    + " AND classification = 'DEPOSIT_MATCHED'",
                file));
    openBreak =
        UUID.fromString(
            text(
                "SELECT id::text FROM ledger.reconciliation_breaks WHERE ledger_id = ?"
                    + " AND kind = 'UNEXPECTED_CREDIT'",
                setup.ledgerId()));
  }

  private static void owner(String... statements) throws SQLException {
    try (Connection connection = connectAsOwner()) {
      connection.setAutoCommit(false);
      try (Statement statement = connection.createStatement()) {
        for (String sql : statements) {
          statement.execute(sql);
        }
        connection.commit();
      } catch (SQLException e) {
        connection.rollback();
        throw e;
      }
    }
  }

  private static void rejected(String sqlState, String... statements) {
    assertThatThrownBy(() -> owner(statements))
        .isInstanceOfSatisfying(
            PSQLException.class,
            e -> assertThat(e.getSQLState()).as(e.getMessage()).isEqualTo(sqlState));
  }

  private void appRejected(String sql) throws SQLException {
    try (Connection connection = dataSource.getConnection();
        PreparedStatement statement = connection.prepareStatement(sql)) {
      assertThatThrownBy(statement::executeUpdate)
          .isInstanceOfSatisfying(
              PSQLException.class,
              e -> assertThat(e.getSQLState()).as(e.getMessage()).isEqualTo("42501"));
    }
  }

  private String receivedCopy(UUID id) {
    String sha = (id.toString().replace("-", "") + "0".repeat(64)).substring(0, 64);
    return "INSERT INTO ledger.inbound_files (id, kind, source, ledger_id, sha256, size_bytes,"
        + " content, received_by_api_key_id)"
        + " SELECT '%s', kind, source, ledger_id, '%s', size_bytes, content,".formatted(id, sha)
        + " received_by_api_key_id FROM ledger.inbound_files WHERE id = '%s'".formatted(file);
  }

  @Test
  void ruleSetVersionsAreRecordedWithClassificationsAndNeverChange() {
    String line = " WHERE id = '" + depositLine + "'";
    assertThat(
            text(
                "SELECT rule_set_version FROM ledger.bank_statement_lines WHERE id = ?",
                depositLine))
        .isEqualTo(RuleSet.VERSION);
    rejected("LL160", "UPDATE ledger.bank_statement_lines SET rule_set_version = 'other'" + line);
    rejected(
        "LL160",
        "UPDATE ledger.reconciliation_breaks SET rule_set_version = 'other' WHERE id = '"
            + openBreak
            + "'");
    rejected(
        "23514",
        "ALTER TABLE ledger.bank_statement_lines DISABLE TRIGGER bank_statement_lines_guarded",
        "UPDATE ledger.bank_statement_lines SET rule_set_version = NULL" + line);
    rejected(
        "23514",
        "ALTER TABLE ledger.reconciliation_breaks DISABLE TRIGGER reconciliation_breaks_guarded",
        "UPDATE ledger.reconciliation_breaks SET rule_set_version = 'Not A Version' WHERE id = '"
            + openBreak
            + "'");
  }

  @Test
  void stagedLinesAreClassifiedOnceAndRetained() {
    String line = " WHERE id = '" + depositLine + "'";
    rejected("LL160", "UPDATE ledger.bank_statement_lines SET amount_minor = 1" + line);
    rejected(
        "LL160",
        "UPDATE ledger.bank_statement_lines SET classification = 'UNEXPECTED_CREDIT',"
            + " matched_batch_id = NULL, transaction_id = NULL"
            + line);
    rejected("LL160", "DELETE FROM ledger.bank_statement_lines" + line);
    assertThatThrownBy(() -> owner("TRUNCATE ledger.bank_statement_lines CASCADE"))
        .isInstanceOf(PSQLException.class);
    rejected(
        "LL160",
        "INSERT INTO ledger.bank_statement_lines (id, file_id, line_no, value_date,"
            + " bank_reference, description, amount_minor, counterparty_reference)"
            + " VALUES (gen_random_uuid(), '%s', 99, current_date, 'X', '', 1, '')"
                .formatted(file));
  }

  @Test
  void inboundFilesKeepTheirContentAndMoveOnlyForward() {
    String where = " WHERE id = '" + file + "'";
    rejected(
        "LL160", "UPDATE ledger.inbound_files SET content = 'x'::bytea, size_bytes = 1" + where);
    rejected(
        "LL160", "UPDATE ledger.inbound_files SET status = 'PARSED', reconciled_at = NULL" + where);
    rejected("LL160", "DELETE FROM ledger.inbound_files" + where);
    assertThatThrownBy(() -> owner("TRUNCATE ledger.inbound_files CASCADE"))
        .isInstanceOf(PSQLException.class);
    rejected("23505", receivedCopy(UUID.randomUUID()).replaceFirst("'[0-9a-f]{64}'", "sha256"));
  }

  @Test
  void aBatchDepositIsMatchedByOneStatementLineOnly() {
    rejected(
        "23505",
        "ALTER TABLE ledger.bank_statement_lines DISABLE TRIGGER bank_statement_lines_guarded",
        "INSERT INTO ledger.bank_statement_lines (id, file_id, line_no, value_date,"
            + " bank_reference, description, amount_minor, counterparty_reference,"
            + " classification, matched_batch_id, transaction_id, classified_at,"
            + " rule_set_version)"
            + " SELECT gen_random_uuid(), file_id, 99, value_date, bank_reference, description,"
            + " amount_minor, counterparty_reference, classification, matched_batch_id,"
            + " gen_random_uuid(), classified_at, rule_set_version"
            + " FROM ledger.bank_statement_lines"
            + " WHERE id = '"
            + depositLine
            + "'");
  }

  @Test
  void aBankTransactionExistsOnlyForItsMatchedStatementLine() {
    rejected(
        "LL161",
        "SET CONSTRAINTS ledger.ledger_transactions_bank_line_recorded IMMEDIATE",
        "INSERT INTO ledger.ledger_transactions (id, ledger_id, description, kind, status,"
            + " effective_at, created_by_api_key_id) SELECT gen_random_uuid(), ledger_id,"
            + " 'forged', 'BANK_FEE', 'POSTED', now(), created_by_api_key_id"
            + " FROM ledger.ledger_transactions WHERE id = '"
            + capture
            + "'");
  }

  @Test
  void fileOutcomesAndBreakTransitionsCarryTheirEvents() {
    UUID received = UUID.randomUUID();
    rejected(
        "LL162",
        "SET CONSTRAINTS ledger.inbound_files_event_recorded IMMEDIATE",
        receivedCopy(received),
        "UPDATE ledger.inbound_files SET status = 'REJECTED', reject_reason = 'FORGED',"
            + " rejected_at = now() WHERE id = '"
            + received
            + "'");
    rejected(
        "LL162",
        "SET CONSTRAINTS ledger.reconciliation_breaks_event_recorded IMMEDIATE",
        "INSERT INTO ledger.reconciliation_breaks (id, ledger_id, currency, file_kind, kind,"
            + " subject_type, dedupe_key, rule_set_version) SELECT gen_random_uuid(),"
            + " ledger_id, currency, file_kind, kind, subject_type, 'forged', rule_set_version"
            + " FROM ledger.reconciliation_breaks"
            + " WHERE id = '"
            + openBreak
            + "'");
    rejected(
        "LL162",
        "SET CONSTRAINTS ledger.reconciliation_breaks_event_recorded IMMEDIATE",
        "UPDATE ledger.reconciliation_breaks SET status = 'RESOLVED', resolution = 'EXTERNAL_FIX',"
            + " resolution_note = 'forged', resolved_at = now(),"
            + " resolved_by_api_key_id = (SELECT received_by_api_key_id FROM ledger.inbound_files"
            + " WHERE id = '"
            + file
            + "') WHERE id = '"
            + openBreak
            + "'");
  }

  @Test
  void reconciliationEventsAreImmutableAndPublished() {
    rejected(
        "LL123",
        "SET CONSTRAINTS ledger.reconciliation_events_outbox_complete IMMEDIATE",
        "INSERT INTO ledger.reconciliation_events (id, ledger_id, kind, break_id, occurred_at)"
            + " SELECT gen_random_uuid(), ledger_id, 'BREAK_RESOLVED', id, now()"
            + " FROM ledger.reconciliation_breaks WHERE id = '"
            + openBreak
            + "'");
    rejected(
        "LL160",
        "UPDATE ledger.reconciliation_events SET occurred_at = now() WHERE file_id = '"
            + file
            + "'");
    rejected("LL160", "DELETE FROM ledger.reconciliation_events WHERE file_id = '" + file + "'");
  }

  @Test
  void aWriteOffNamesAPostedAdjustmentOfBankCash() {
    rejected(
        "LL160",
        "SET CONSTRAINTS ledger.reconciliation_breaks_write_off_checked IMMEDIATE",
        "UPDATE ledger.reconciliation_breaks SET status = 'RESOLVED', resolution = 'WRITTEN_OFF',"
            + " resolution_note = 'forged', resolved_at = now(),"
            + " approval_request_id = gen_random_uuid(), adjustment_transaction_id = '"
            + capture
            + "', resolved_by_api_key_id = (SELECT received_by_api_key_id"
            + " FROM ledger.inbound_files WHERE id = '"
            + file
            + "') WHERE id = '"
            + openBreak
            + "'");
  }

  @Test
  void theRuntimeRoleChangesOnlyItsGrantedColumnsAndNeverWritesThroughViews() throws SQLException {
    appRejected("UPDATE ledger.bank_statement_lines SET amount_minor = 1");
    appRejected("UPDATE ledger.inbound_files SET content = 'x'::bytea");
    appRejected("DELETE FROM ledger.reconciliation_breaks");
    appRejected("UPDATE ledger.reconciliation_events SET occurred_at = now()");
    appRejected("UPDATE ledger.settlement_deposits_view SET transaction_id = NULL");
    appRejected("DELETE FROM ledger.cleared_payouts_view");
    appRejected(
        "UPDATE ledger.reconciliation_settings_view SET require_reconciled_settlement = true");
  }
}
