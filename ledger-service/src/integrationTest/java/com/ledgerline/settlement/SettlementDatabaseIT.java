package com.ledgerline.settlement;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.TestPrincipals;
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
 * Proves the database enforces settlement on its own: settled data is created through the
 * application, then every tampering statement runs as the schema owner using raw SQL that bypasses
 * the application.
 */
class SettlementDatabaseIT extends SettlementTestSupport {

  private static final String STL_D = "STL-D";

  private Setup setup;
  private UUID payment;
  private UUID batchId;
  private LocalDate date;

  @BeforeEach
  void settleOnePayment() {
    setup = setUp(STL_D, SIM_A, "USD", 100, "0.05");
    payment = capturedCard(setup, "25.00", "USD");
    date = settlementDateOf(List.of(captureTransaction(payment)));
    assertThat(launch(STL_D, setup.ledgerId(), USD, date).status()).isEqualTo("COMPLETED");
    batchId = UUID.fromString(onlyBatch(setup.ledgerId()).path("id").asString());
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

  private UUID processorId() {
    return UUID.fromString(
        text("SELECT processor_id::text FROM ledger.settlement_batches WHERE id = ?", batchId));
  }

  private UUID integrationId() {
    return UUID.fromString(
        text("SELECT integration_id::text FROM ledger.settlement_batches WHERE id = ?", batchId));
  }

  private String openBatch(UUID id, LocalDate on) {
    return "INSERT INTO ledger.settlement_batches"
        + " (id, integration_id, ledger_id, processor_id, currency, settlement_date, status)"
        + " VALUES ('%s', '%s', '%s', '%s', 'USD', '%s', 'OPEN')"
            .formatted(id, integrationId(), setup.ledgerId(), processorId(), on);
  }

  private String copyOfItem(UUID newBatch) {
    return "INSERT INTO ledger.settlement_items (id, batch_id, payment_id, refund_id,"
        + " source_transaction_id, kind, gross_minor, processor_fee_minor, net_minor,"
        + " captured_or_refunded_at, late)"
        + " SELECT gen_random_uuid(), '%s', payment_id, refund_id, source_transaction_id, kind,"
            .formatted(newBatch)
        + " gross_minor, processor_fee_minor, net_minor, captured_or_refunded_at, true"
        + " FROM ledger.settlement_items WHERE batch_id = '%s'".formatted(batchId);
  }

  @Test
  void settlementItemsAreImmutableAndRetained() {
    rejected(
        "LL142",
        "UPDATE ledger.settlement_items SET late = true WHERE batch_id = '" + batchId + "'");
    rejected("LL142", "DELETE FROM ledger.settlement_items WHERE batch_id = '" + batchId + "'");
    assertThatThrownBy(() -> owner("TRUNCATE ledger.settlement_items CASCADE"))
        .isInstanceOf(PSQLException.class);
  }

  @Test
  void aSourceTransactionSettlesInOneBatchOnly() {
    UUID other = UUID.randomUUID();
    rejected("23505", openBatch(other, date.plusDays(30)), copyOfItem(other));
  }

  @Test
  void itemsEnterOnlyOpenBatchesAndOnlyAsSettleableCardItemsOfTheBatchsProcessor() {
    UUID other = UUID.randomUUID();
    rejected(
        "LL142",
        "INSERT INTO ledger.settlement_items (id, batch_id, payment_id, refund_id,"
            + " source_transaction_id, kind, gross_minor, processor_fee_minor, net_minor,"
            + " captured_or_refunded_at, late)"
            + " SELECT gen_random_uuid(), batch_id, payment_id, refund_id, source_transaction_id,"
            + " kind, gross_minor, processor_fee_minor, net_minor, captured_or_refunded_at, late"
            + " FROM ledger.settlement_items WHERE batch_id = '"
            + batchId
            + "'");
    rejected(
        "LL142",
        openBatch(other, date.plusDays(30)),
        copyOfItem(other)
            .replace(
                " gross_minor, processor_fee_minor, net_minor, captured_or_refunded_at, true",
                " gross_minor + 1, processor_fee_minor, net_minor + 1, captured_or_refunded_at,"
                    + " true"));
    UUID walletPayment = walletCapture();
    rejected(
        "LL142",
        openBatch(other, date.plusDays(30)),
        "INSERT INTO ledger.settlement_items (id, batch_id, payment_id, source_transaction_id,"
            + " kind, gross_minor, processor_fee_minor, net_minor, captured_or_refunded_at, late)"
            + " SELECT gen_random_uuid(), '%s', p.id, h.capture_transaction_id, 'CAPTURE',"
                .formatted(other)
            + " p.captured_amount_minor, 0, p.captured_amount_minor, t.effective_at, false"
            + " FROM ledger.payment_intents p JOIN ledger.holds h ON h.id = p.hold_id"
            + " JOIN ledger.ledger_transactions t ON t.id = h.capture_transaction_id"
            + " WHERE p.id = '%s'".formatted(walletPayment));
  }

  private UUID walletCapture() {
    Response funded =
        postTransaction(
            setup.ledgerId(),
            admin,
            UUID.randomUUID().toString(),
            transfer(setup.bankCash(), setup.wallet(), "10.00", "USD"));
    assertThat(funded.status()).as(funded.text()).isEqualTo(201);
    Response wallet =
        createPayment(
            UUID.randomUUID().toString(),
            walletPayment(setup.merchantId(), "4.00", setup.wallet(), "AUTOMATIC"));
    assertThat(wallet.json().path("status").asString()).isEqualTo("CAPTURED");
    return id(wallet);
  }

  @Test
  void aClosedBatchIsFinal() {
    rejected(
        "LL141",
        "UPDATE ledger.settlement_batches SET status = 'OPEN' WHERE id = '" + batchId + "'");
    rejected(
        "LL141",
        "UPDATE ledger.settlement_batches SET gross_minor = gross_minor + 1,"
            + " net_minor = net_minor + 1 WHERE id = '"
            + batchId
            + "'");
    rejected("LL141", "DELETE FROM ledger.settlement_batches WHERE id = '" + batchId + "'");
  }

  @Test
  void batchesAreCreatedOpenAndMoveOnlyForward() {
    UUID other = UUID.randomUUID();
    rejected("LL141", openBatch(other, date.plusDays(30)).replace("'OPEN')", "'CLOSING')"));
    rejected(
        "LL141",
        openBatch(other, date.plusDays(30)),
        "UPDATE ledger.settlement_batches SET status = 'CLOSED', gross_minor = 0, fee_minor = 0,"
            + " net_minor = 0, item_count = 0, closed_at = now(), closed_by_api_key_id = '"
            + TestPrincipals.SYSTEM_KEY_ID
            + "' WHERE id = '"
            + other
            + "'");
  }

  @Test
  void aClosingBatchIsNeverCommitted() {
    UUID other = UUID.randomUUID();
    rejected(
        "LL143",
        openBatch(other, date.plusDays(30)),
        "UPDATE ledger.settlement_batches SET status = 'CLOSING' WHERE id = '" + other + "'");
  }

  @Test
  void closedTotalsMustEqualTheItems() {
    UUID other = UUID.randomUUID();
    rejected(
        "LL143",
        openBatch(other, date.plusDays(30)),
        "UPDATE ledger.settlement_batches SET status = 'CLOSING' WHERE id = '" + other + "'",
        "UPDATE ledger.settlement_batches SET status = 'CLOSED', gross_minor = 0, fee_minor = 0,"
            + " net_minor = 0, item_count = 1, closed_at = now(), closed_by_api_key_id = '"
            + TestPrincipals.SYSTEM_KEY_ID
            + "' WHERE id = '"
            + other
            + "'");
  }

  @Test
  void aClosedBatchWithoutItsEventFailsAtCommit() {
    UUID other = UUID.randomUUID();
    rejected(
        "LL123",
        openBatch(other, date.plusDays(30)),
        "UPDATE ledger.settlement_batches SET status = 'CLOSING' WHERE id = '" + other + "'",
        "UPDATE ledger.settlement_batches SET status = 'CLOSED', gross_minor = 0, fee_minor = 0,"
            + " net_minor = 0, item_count = 0, closed_at = now(), closed_by_api_key_id = '"
            + TestPrincipals.SYSTEM_KEY_ID
            + "' WHERE id = '"
            + other
            + "'");
  }

  @Test
  void aSettlementTransactionMustBeTheExactPostingOfItsBatch() throws SQLException {
    JsonNode batch = batch(batchId);
    UUID transaction = UUID.fromString(batch.path("settlementTransactionId").asString());
    rejected(
        "LL144",
        "SET CONSTRAINTS ledger.ledger_transactions_settlement_recorded IMMEDIATE",
        "INSERT INTO ledger.ledger_transactions (id, ledger_id, description, kind, status,"
            + " effective_at, created_by_api_key_id)"
            + " SELECT gen_random_uuid(), ledger_id, 'forged', 'SETTLEMENT', 'POSTED', now(),"
            + " created_by_api_key_id FROM ledger.ledger_transactions WHERE id = '"
            + transaction
            + "'");
    assertThat(count("SELECT count(*) FROM ledger.entries WHERE transaction_id = ?", transaction))
        .isEqualTo(3);
  }

  @Test
  void aSettlementIsNotReversible() {
    UUID transaction = UUID.fromString(batch(batchId).path("settlementTransactionId").asString());
    Response reversal =
        postWithKey(
            "/v1/transactions/" + transaction + "/reversal",
            admin,
            UUID.randomUUID().toString(),
            "{\"description\":\"undo\"}");
    assertThat(reversal.status()).as(reversal.text()).isEqualTo(422);
    assertThat(reversal.code()).isEqualTo("TRANSACTION_NOT_REVERSIBLE");
  }

  @Test
  void calendarsTermsAndFeesAcceptOnlyTheirMutableChanges() throws SQLException {
    rejected(
        "LL140",
        "UPDATE ledger.business_calendars SET time_zone = 'Europe/Paris' WHERE code = '"
            + CALENDAR
            + "'");
    rejected(
        "LL140",
        "INSERT INTO ledger.business_calendars (code, time_zone, created_by_api_key_id)"
            + " VALUES ('BAD-ZONE', 'Mars/Olympus', '"
            + TestPrincipals.SYSTEM_KEY_ID
            + "')");
    rejected(
        "LL140",
        "UPDATE ledger.settlement_terms SET currency = 'EUR' WHERE integration_id = '"
            + integrationId()
            + "'");
    rejected(
        "LL140",
        "UPDATE ledger.processor_fee_schedules SET created_at = now() WHERE integration_id = '"
            + integrationId()
            + "'");
    rejected(
        "LL140",
        "DELETE FROM ledger.settlement_terms WHERE integration_id = '" + integrationId() + "'");
    owner(
        "UPDATE ledger.processor_fee_schedules SET fee_bps = fee_bps WHERE integration_id = '"
            + integrationId()
            + "'");
  }

  @Test
  void theApplicationRoleCannotRewriteSettlement() throws SQLException {
    try (Connection connection = dataSource.getConnection();
        PreparedStatement statement =
            connection.prepareStatement("UPDATE ledger.settlement_items SET late = true")) {
      assertThatThrownBy(statement::executeUpdate)
          .isInstanceOfSatisfying(
              PSQLException.class, e -> assertThat(e.getSQLState()).isEqualTo("42501"));
    }
  }
}
