package com.ledgerline.payouts;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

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

/**
 * Proves the database enforces payouts on its own: one payout is created through the application,
 * then every tampering statement runs as the schema owner using raw SQL that bypasses it.
 */
class PayoutDatabaseIT extends PayoutTestSupport {

  private static final String PO_D = "PO-D";

  private Setup setup;
  private UUID capture;
  private UUID payoutId;
  private LocalDate date;

  @BeforeEach
  void createOnePayout() {
    setup = setUp(PO_D, SIM_A, "USD", 0, "0");
    dailySettings(setup.merchantId(), 2, "1.00", "USD");
    UUID payment = capturedCard(setup.merchantId(), "10.00", "USD");
    capture = captureTransaction(payment);
    settle(PO_D, setup.ledgerId(), "USD", List.of(capture));
    date = lastBusinessDay();
    assemble(setup.ledgerId(), "USD", date);
    payoutId =
        UUID.fromString(
            text("SELECT id::text FROM ledger.payouts WHERE merchant_id = ?", setup.merchantId()));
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

  private String copyOfPayout(UUID id, LocalDate on, String transaction) {
    return "INSERT INTO ledger.payouts (id, ledger_id, merchant_id, currency, payout_date,"
        + " expected_arrival_date, status, amount_minor, item_count, destination_token,"
        + " destination_last4, payout_transaction_id, created_by_api_key_id)"
        + " SELECT '%s', ledger_id, merchant_id, currency, '%s', '%s', 'CREATED', amount_minor,"
            .formatted(id, on, on)
        + " item_count, destination_token, destination_last4, '%s', created_by_api_key_id"
            .formatted(transaction)
        + " FROM ledger.payouts WHERE id = '%s'".formatted(payoutId);
  }

  private String itemOf(UUID payout, UUID source, long amount) {
    return "INSERT INTO ledger.payout_items (id, payout_id, source_transaction_id, movement,"
        + " merchant_amount_minor, active)"
        + " VALUES (gen_random_uuid(), '%s', '%s', 'CAPTURE', %d, true)"
            .formatted(payout, source, amount);
  }

  @Test
  void aSourceTransactionIsInAtMostOneActivePayoutItem() {
    rejected("23505", itemOf(payoutId, capture, 1000));
  }

  @Test
  void itemsEnterOnlyAsEligibleMovementsOfThePayoutsMerchant() {
    UUID unsettled = captureTransaction(capturedCard(setup.merchantId(), "3.00", "USD"));
    rejected("LL151", itemOf(payoutId, unsettled, 300));
    UUID other = UUID.randomUUID();
    String copy = copyOfPayout(other, date.plusDays(1), capture.toString());
    rejected("LL151", copy, itemOf(other, capture, 999));
    rejected("LL151", copy, itemOf(other, capture, 1000).replace(", true)", ", false)"));
  }

  @Test
  void itemsAreRetainedAndReleasedOnlyByACancelOrReturn() {
    rejected(
        "LL150",
        "UPDATE ledger.payout_items SET active = false, deactivated_at = now()"
            + " WHERE payout_id = '"
            + payoutId
            + "'");
    rejected(
        "LL150",
        "UPDATE ledger.payout_items SET merchant_amount_minor = 1 WHERE payout_id = '"
            + payoutId
            + "'");
    rejected("LL150", "DELETE FROM ledger.payout_items WHERE payout_id = '" + payoutId + "'");
    assertThatThrownBy(() -> owner("TRUNCATE ledger.payout_items CASCADE"))
        .isInstanceOf(PSQLException.class);
  }

  @Test
  void payoutsMoveOnlyAlongTheirLifecycleAndAreRetained() {
    rejected(
        "LL150",
        "UPDATE ledger.payouts SET status = 'PAID', paid_at = now(), submitted_at = now(),"
            + " outcome_by_api_key_id = created_by_api_key_id WHERE id = '"
            + payoutId
            + "'");
    rejected("LL150", "UPDATE ledger.payouts SET amount_minor = 1 WHERE id = '" + payoutId + "'");
    rejected("LL150", "DELETE FROM ledger.payouts WHERE id = '" + payoutId + "'");
    assertThatThrownBy(() -> owner("TRUNCATE ledger.payouts CASCADE"))
        .isInstanceOf(PSQLException.class);
    UUID other = UUID.randomUUID();
    rejected(
        "LL150",
        copyOfPayout(other, date.plusDays(1), capture.toString())
            .replace("'CREATED', amount_minor", "'SUBMITTED', amount_minor"));
  }

  @Test
  void aPayoutMustEqualItsItemsAndRecordAPayoutTransaction() {
    UUID other = UUID.randomUUID();
    rejected(
        "LL152",
        "SET CONSTRAINTS ledger.payouts_consistent IMMEDIATE",
        copyOfPayout(other, date.plusDays(1), capture.toString()));
  }

  @Test
  void aPayoutTransactionExistsOnlyWithItsPayout() {
    UUID transaction =
        UUID.fromString(
            text("SELECT payout_transaction_id::text FROM ledger.payouts WHERE id = ?", payoutId));
    rejected(
        "LL153",
        "SET CONSTRAINTS ledger.ledger_transactions_payout_recorded IMMEDIATE",
        "INSERT INTO ledger.ledger_transactions (id, ledger_id, description, kind, status,"
            + " effective_at, created_by_api_key_id)"
            + " SELECT gen_random_uuid(), ledger_id, 'forged', 'PAYOUT', 'POSTED', now(),"
            + " created_by_api_key_id FROM ledger.ledger_transactions WHERE id = '"
            + transaction
            + "'");
  }

  @Test
  void aPayoutNeverLeavesTheMerchantPayableNegative() {
    rejected(
        "LL155",
        "SET CONSTRAINTS ledger.payouts_funded IMMEDIATE",
        "UPDATE ledger.account_balances SET posted_debits = posted_debits + 500"
            + " WHERE account_id = '"
            + merchantPayable(setup)
            + "'",
        copyOfPayout(UUID.randomUUID(), date.plusDays(1), capture.toString()));
  }

  @Test
  void aPayoutWithoutAMerchantBalanceIsRejected() {
    rejected(
        "LL155",
        "ALTER TABLE ledger.account_balances DISABLE TRIGGER USER",
        "DELETE FROM ledger.account_balances WHERE account_id = '" + merchantPayable(setup) + "'",
        "SET CONSTRAINTS ledger.payouts_funded IMMEDIATE",
        copyOfPayout(UUID.randomUUID(), date.plusDays(1), capture.toString()));
  }

  @Test
  void aDestinationIsInvalidatedOnlyByAReturnToThatDestination() {
    String invalidate =
        "UPDATE ledger.merchant_payout_settings SET destination_status = 'INVALID',"
            + " destination_invalidated_by_payout_id = '%s', destination_invalidated_at = now()"
            + " WHERE merchant_id = '"
            + setup.merchantId()
            + "'";
    rejected("LL150", invalidate.formatted(payoutId));
    rejected(
        "LL150",
        "UPDATE ledger.merchant_payout_settings SET destination_status = 'INVALID'"
            + " WHERE merchant_id = '"
            + setup.merchantId()
            + "'");
  }

  @Test
  void aFileMustAgreeWithItsPayoutsAndIsImmutable() throws SQLException {
    UUID file = UUID.randomUUID();
    String insertFile =
        "INSERT INTO ledger.payout_files (id, ledger_id, currency, payout_date, file_sequence,"
            + " format_version, payout_count, total_minor, sha256, created_by_api_key_id)"
            + " SELECT '%s', ledger_id, currency, '%s', 9, 'LLPAYOUT-1', 1, 1000, '%s',"
                .formatted(file, date, "0".repeat(64))
            + " created_by_api_key_id FROM ledger.payouts WHERE id = '%s'".formatted(payoutId);
    rejected("LL154", "SET CONSTRAINTS ledger.payout_files_consistent IMMEDIATE", insertFile);

    assertThat(launchFile(setup.ledgerId(), "USD", date).status()).isEqualTo("COMPLETED");
    String recorded =
        text("SELECT payout_file_id::text FROM ledger.payouts WHERE id = ?", payoutId);
    rejected(
        "LL150",
        "UPDATE ledger.payout_files SET total_minor = total_minor + 1 WHERE id = '"
            + recorded
            + "'");
    rejected("LL150", "DELETE FROM ledger.payout_files WHERE id = '" + recorded + "'");
    rejected(
        "LL150",
        "UPDATE ledger.payouts SET status = 'CREATED', payout_file_id = NULL, submitted_at = NULL"
            + " WHERE id = '"
            + payoutId
            + "'");
  }

  @Test
  void aPayoutStateIsNeverRecordedWithoutItsOutboxEvent() {
    rejected(
        "LL123",
        "SET CONSTRAINTS ledger.payout_events_outbox_complete IMMEDIATE",
        "INSERT INTO ledger.payout_events (id, payout_id, ledger_id, merchant_id, status,"
            + " occurred_at) SELECT gen_random_uuid(), id, ledger_id, merchant_id, 'PAID', now()"
            + " FROM ledger.payouts WHERE id = '"
            + payoutId
            + "'");
  }

  @Test
  void destinationsAreSyntheticTokensAndLastFourDigitsOnly() {
    rejected(
        "23514",
        "UPDATE ledger.merchant_payout_settings SET destination_token = '021000021000123456789'"
            + " WHERE merchant_id = '"
            + setup.merchantId()
            + "'");
    rejected(
        "23514",
        "UPDATE ledger.merchant_payout_settings SET destination_last4 = '000123456789'"
            + " WHERE merchant_id = '"
            + setup.merchantId()
            + "'");
    rejected("LL150", "DELETE FROM ledger.merchant_payout_settings");
    Response accountNumber =
        putSettings(
            setup.merchantId(),
            """
            {"schedule":"DAILY","calendarCode":"%s","payoutLagBusinessDays":0,\
            "minimumPayout":{"amount":"1.00","currency":"USD"},\
            "destinationToken":"021000021000123456789",\
            "destinationLast4":"000123456789","payoutsEnabled":true,"walletHoldBusinessDays":2}\
            """
                .formatted(CALENDAR));
    assertThat(accountNumber.status()).as(accountNumber.text()).isEqualTo(422);
  }

  @Test
  void theApplicationRoleCannotRewritePayoutsOrWriteThroughViews() throws SQLException {
    appRejected("UPDATE ledger.payouts SET amount_minor = 1");
    appRejected("UPDATE ledger.payout_items SET merchant_amount_minor = 1");
    appRejected("UPDATE ledger.payout_files SET total_minor = 1");
    appRejected("DELETE FROM ledger.payouts");
    appRejected(
        "INSERT INTO ledger.merchants_view SELECT * FROM ledger.merchants_view WHERE false");
    appRejected("UPDATE ledger.business_calendars_view SET time_zone = time_zone WHERE false");
  }
}
