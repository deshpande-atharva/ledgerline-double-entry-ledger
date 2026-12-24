package com.ledgerline.ledger;

import static com.ledgerline.ledger.RawLedgerSql.EFFECTIVE;
import static com.ledgerline.ledger.RawLedgerSql.SYSTEM_PRINCIPAL;
import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatCode;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.PostgresTestSupport;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Timestamp;
import java.time.Instant;
import java.util.UUID;
import org.assertj.core.api.ThrowableAssert.ThrowingCallable;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.postgresql.util.PSQLException;

/**
 * Proves the database enforces the payment state machine, the immutability of payment records and
 * processor assignment, and the ledger effects of captured payments on its own: every statement
 * runs as the schema owner using raw SQL that bypasses the application.
 */
class PaymentDatabaseIT extends PostgresTestSupport {

  private static final String EXPIRES_IN_A_WEEK =
      "authorization_expires_at = now() + interval '7 days'";

  private Connection connection;
  private RawLedgerSql sql;
  private UUID ledger;
  private UUID payable;
  private UUID receivableA;
  private UUID feeRevenue;
  private UUID cash;
  private UUID wallet;
  private UUID merchant;
  private UUID processorA;
  private UUID processorB;
  private long version;

  @BeforeEach
  void createParties() throws SQLException {
    try (Connection setup = connectAsOwner()) {
      RawLedgerSql raw = new RawLedgerSql(setup);
      ledger = raw.ledger("USD");
      payable = raw.account(ledger, "MERCHANT_PAYABLE", "USD", "CREDIT", true);
      receivableA = raw.account(ledger, "RECEIVABLE_A", "USD", "DEBIT", true);
      UUID receivableB = raw.account(ledger, "RECEIVABLE_B", "USD", "DEBIT", true);
      cash = raw.account(ledger, "CASH", "USD", "DEBIT", true);
      wallet = raw.account(ledger, "WALLET", "USD", "CREDIT", true);
      feeRevenue = feeRevenueAccount(raw);
      merchant = merchant(raw, payable);
      processorA = processor(raw, "RAW-A", receivableA);
      processorB = processor(raw, "RAW-B", receivableB);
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
  void legalCardLifecycleCommits() throws SQLException {
    UUID payment = cardPayment(1_000);
    move(payment, "AUTHORIZING", "processor_id = '" + processorA + "'");
    move(payment, "AUTHORIZED", "processor_reference = 'auth-1', " + EXPIRES_IN_A_WEEK);

    assertThatCode(connection::commit).doesNotThrowAnyException();
  }

  @Test
  void paymentsAreCreatedWithoutAnOutcome() {
    assertSqlState(
        () ->
            sql.update(
                "INSERT INTO ledger.payment_intents (id, ledger_id, merchant_id, method,"
                    + " amount_minor, currency, capture_mode, card_token, status, fee_bps,"
                    + " fee_fixed_minor, created_by_api_key_id)"
                    + " VALUES (?, ?, ?, 'CARD', 1000, 'USD', 'MANUAL', 'tok_visa', 'AUTHORIZED',"
                    + " 0, 0, ?)",
                UUID.randomUUID(),
                ledger,
                merchant,
                SYSTEM_PRINCIPAL),
        "LL101",
        "created in status CREATED");
  }

  @Test
  void illegalTransitionIsRejected() throws SQLException {
    UUID payment = cardPayment(1_000);
    move(payment, "AUTHORIZING", "processor_id = '" + processorA + "'");

    assertSqlState(() -> move(payment, "CAPTURING", null), "LL101", "may not move from");
  }

  @Test
  void unknownOutcomeCannotBeResolvedToCapturedWithoutCapturing() throws SQLException {
    UUID payment = cardPayment(1_000);
    move(payment, "AUTHORIZING", "processor_id = '" + processorA + "'");
    move(payment, "AUTH_UNKNOWN", null);

    assertSqlState(() -> move(payment, "CAPTURING", null), "LL101", "may not move from");
  }

  @Test
  void updatesMustIncrementTheVersion() throws SQLException {
    UUID payment = cardPayment(1_000);

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_intents SET next_resolution_at = now() WHERE id = ?",
                payment),
        "LL101",
        "must increment its version");
  }

  @Test
  void paymentIdentityIsImmutable() throws SQLException {
    UUID payment = cardPayment(1_000);

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_intents SET amount_minor = 2000, version = version + 1"
                    + " WHERE id = ?",
                payment),
        "LL101",
        "immutable");
  }

  @Test
  void processorAssignmentNeverChanges() throws SQLException {
    UUID payment = cardPayment(1_000);
    move(payment, "AUTHORIZING", "processor_id = '" + processorA + "'");

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_intents SET processor_id = ?, version = version + 1"
                    + " WHERE id = ?",
                processorB,
                payment),
        "LL101",
        "written once");
  }

  @Test
  void attemptsGoOnlyToThePaymentsOwnProcessor() throws SQLException {
    UUID payment = cardPayment(1_000);
    move(payment, "AUTHORIZING", "processor_id = '" + processorA + "'");

    assertSqlState(
        () -> attempt(payment, processorB, 1, "PENDING"),
        "23503",
        "payment_attempts_payment_processor_fk");
  }

  @Test
  void paymentsAreNeverDeletedOrTruncated() throws SQLException {
    UUID payment = cardPayment(1_000);
    connection.commit();

    assertSqlState(
        () -> sql.update("DELETE FROM ledger.payment_intents WHERE id = ?", payment),
        "LL101",
        "retained");
    connection.rollback();
    assertSqlState(() -> sql.update("TRUNCATE ledger.payment_intents CASCADE"), "LL012", "");
  }

  @Test
  void cardTokensMustBeSimulatedTokens() throws SQLException {
    assertSqlState(
        () -> cardPayment(1_000, "tok_1234567890123456"),
        "23514",
        "payment_intents_card_token_simulated");
    connection.rollback();
    assertSqlState(
        () -> cardPayment(1_000, "1234567890123456"),
        "23514",
        "payment_intents_card_token_simulated");
  }

  @Test
  void consistentCardCaptureCommits() throws SQLException {
    UUID payment = authorizedCardPayment(1_000);
    move(payment, "CAPTURING", null);
    UUID txn = capturePosting(1_000, 970, 30);
    capture(payment, 1_000, 30, txn);

    assertThatCode(connection::commit).doesNotThrowAnyException();
  }

  @Test
  void cardCaptureMustMoveGrossNetAndFee() throws SQLException {
    UUID payment = authorizedCardPayment(1_000);
    move(payment, "CAPTURING", null);
    UUID txn = capturePosting(1_000, 980, 20);
    capture(payment, 1_000, 30, txn);

    assertCommitFails("LL100", "does not move gross, net and fee");
  }

  @Test
  void capturedCardPaymentNeedsItsCaptureTransaction() throws SQLException {
    UUID payment = authorizedCardPayment(1_000);
    move(payment, "CAPTURING", null);

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_intents SET status = 'CAPTURED',"
                    + " captured_amount_minor = 1000, fee_minor = 0, fee_account_id = ?,"
                    + " version = version + 1 WHERE id = ?",
                feeRevenue,
                payment),
        "23514",
        "payment_intents_card_capture_transaction");
  }

  @Test
  void captureCannotExceedTheAuthorizedAmount() throws SQLException {
    UUID payment = authorizedCardPayment(1_000);
    move(payment, "CAPTURING", null);
    UUID txn = capturePosting(1_200, 1_200, 0);

    assertSqlState(
        () -> capture(payment, 1_200, 0, txn),
        "23514",
        "payment_intents_captured_within_authorized");
  }

  @Test
  void paymentTransactionWithoutAPaymentIsRejected() throws SQLException {
    capturePosting(1_000, 1_000, 0);

    assertCommitFails("LL102", "has no payment recording it");
  }

  @Test
  void declinedPaymentCannotCarryALedgerEffect() throws SQLException {
    UUID payment = cardPayment(1_000);
    move(payment, "AUTHORIZING", "processor_id = '" + processorA + "'");
    UUID txn = capturePosting(1_000, 1_000, 0);

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_intents SET status = 'DECLINED', failure_code = 'DECLINED',"
                    + " capture_transaction_id = ?, version = version + 1 WHERE id = ?",
                txn,
                payment),
        "23514",
        "payment_intents_card_capture_transaction");
  }

  @Test
  void refundTransactionWithoutARefundIsRejected() throws SQLException {
    refundPosting(100, receivableA);

    assertCommitFails("LL102", "has no payment recording it");
  }

  @Test
  void partialThenFullRefundCommits() throws SQLException {
    UUID payment = capturedCardPayment(1_000);
    UUID first = refundRow(payment, 400);
    succeed(first, refundPosting(400, receivableA));
    move(payment, "PARTIALLY_REFUNDED", null);
    UUID second = refundRow(payment, 600);
    succeed(second, refundPosting(600, receivableA));
    move(payment, "REFUNDED", null);

    assertThatCode(connection::commit).doesNotThrowAnyException();
  }

  @Test
  void refundsInProgressCannotExceedTheCapturedAmount() throws SQLException {
    UUID payment = capturedCardPayment(1_000);
    refundRow(payment, 600);
    sql.update(
        "UPDATE ledger.payment_refunds SET status = 'UNKNOWN' WHERE id = ?",
        refundRow(payment, 401));

    assertCommitFails("LL111", "exceed the captured amount");
  }

  @Test
  void failedRefundReleasesItsReservation() throws SQLException {
    UUID payment = capturedCardPayment(1_000);
    sql.update(
        "UPDATE ledger.payment_refunds SET status = 'FAILED', completed_at = now() WHERE id = ?",
        refundRow(payment, 1_000));
    refundRow(payment, 1_000);

    assertThatCode(connection::commit).doesNotThrowAnyException();
  }

  @Test
  void concurrentRefundsAreCheckedOneAfterTheOther() throws Exception {
    UUID payment = capturedCardPayment(1_000);
    connection.commit();
    try (Connection other = connectAsOwner()) {
      other.setAutoCommit(false);
      RawLedgerSql otherSql = new RawLedgerSql(other);
      otherSql.update("SET lock_timeout = '10s'");
      sql.update("SET lock_timeout = '10s'");
      refundRow(otherSql, payment, 600);
      refundRow(payment, 600);
      connection.commit();

      assertSqlState(other::commit, "LL111", "exceed the captured amount");
    }
    assertThat(
            countWhere("SELECT count(*) FROM ledger.payment_refunds WHERE payment_id = ?", payment))
        .isEqualTo(1);
  }

  @Test
  void neverCapturedPaymentCannotBeRefunded() throws SQLException {
    refundRow(authorizedCardPayment(1_000), 100);

    assertCommitFails("LL110", "never captured");
  }

  @Test
  void paymentStatusMustFollowTheRefundedTotal() throws SQLException {
    UUID payment = capturedCardPayment(1_000);
    succeed(refundRow(payment, 400), refundPosting(400, receivableA));

    assertCommitFails("LL110", "is CAPTURED but 400 of 1000 is refunded");
  }

  @Test
  void refundPostingMustMoveTheRefundAmount() throws SQLException {
    UUID payment = capturedCardPayment(1_000);
    succeed(refundRow(payment, 400), refundPosting(300, receivableA));
    move(payment, "PARTIALLY_REFUNDED", null);

    assertCommitFails("LL110", "does not move the refund amount");
  }

  @Test
  void cardRefundMustCreditTheProcessorReceivable() throws SQLException {
    UUID payment = capturedCardPayment(1_000);
    succeed(refundRow(payment, 400), refundPosting(400, cash));
    move(payment, "PARTIALLY_REFUNDED", null);

    assertCommitFails("LL110", "does not move the refund amount");
  }

  @Test
  void succeededRefundNeedsItsTransaction() throws SQLException {
    UUID refund = refundRow(capturedCardPayment(1_000), 400);

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_refunds SET status = 'SUCCEEDED', completed_at = now()"
                    + " WHERE id = ?",
                refund),
        "23514",
        "payment_refunds_transaction_on_success");
  }

  @Test
  void refundsMoveOnlyForwardAndAreRetained() throws SQLException {
    UUID payment = capturedCardPayment(1_000);
    UUID refund = refundRow(payment, 400);
    sql.update(
        "UPDATE ledger.payment_refunds SET status = 'FAILED', completed_at = now() WHERE id = ?",
        refund);
    sql.update("SAVEPOINT s");

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_refunds SET status = 'UNKNOWN', completed_at = NULL"
                    + " WHERE id = ?",
                refund),
        "LL109",
        "may not move from FAILED to UNKNOWN");
    sql.update("ROLLBACK TO SAVEPOINT s");
    assertSqlState(
        () -> sql.update("UPDATE ledger.payment_refunds SET amount_minor = 1 WHERE id = ?", refund),
        "LL109",
        "immutable");
    sql.update("ROLLBACK TO SAVEPOINT s");
    assertSqlState(
        () -> sql.update("DELETE FROM ledger.payment_refunds WHERE id = ?", refund),
        "LL109",
        "retained");
  }

  @Test
  void refundsAreNeverTruncated() {
    assertSqlState(
        () -> sql.update("TRUNCATE ledger.payment_refunds CASCADE"), "LL012", "truncate");
  }

  @Test
  void refundsAreCreatedWithoutAnOutcome() throws SQLException {
    UUID payment = capturedCardPayment(1_000);

    assertSqlState(
        () ->
            sql.update(
                "INSERT INTO ledger.payment_refunds (id, payment_id, ledger_id, amount_minor,"
                    + " reason, status, completed_at, created_by_api_key_id)"
                    + " VALUES (?, ?, ?, 100, 'r', 'FAILED', now(), ?)",
                UUID.randomUUID(),
                payment,
                ledger,
                SYSTEM_PRINCIPAL),
        "LL109",
        "created PROCESSING");
  }

  @Test
  void refundAttemptMustBelongToARefundOfThatPayment() throws SQLException {
    UUID payment = capturedCardPayment(1_000);

    assertSqlState(
        () ->
            sql.update(
                "INSERT INTO ledger.payment_attempts (id, payment_id, processor_id, operation,"
                    + " request_kind, processor_idempotency_key, attempt_no, amount_minor,"
                    + " sent_at, outcome) VALUES (?, ?, ?, 'REFUND', 'SEND', 'k', 9, 100, now(),"
                    + " 'PENDING')",
                UUID.randomUUID(),
                payment,
                processorA),
        "23514",
        "refund");
  }

  @Test
  void attemptsAreCompletedOnceAndNeverDeleted() throws SQLException {
    UUID payment = cardPayment(1_000);
    move(payment, "AUTHORIZING", "processor_id = '" + processorA + "'");
    UUID attempt = attempt(payment, processorA, 1, "PENDING");
    int completed =
        sql.update(
            "UPDATE ledger.payment_attempts SET outcome = 'UNKNOWN', completed_at = now(),"
                + " error_class = 'READ_TIMEOUT' WHERE id = ?",
            attempt);
    assertThat(completed).isEqualTo(1);
    connection.commit();

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_attempts SET outcome = 'SUCCEEDED' WHERE id = ?", attempt),
        "LL104",
        "completed once");
    connection.rollback();
    assertSqlState(
        () -> sql.update("DELETE FROM ledger.payment_attempts WHERE id = ?", attempt),
        "LL104",
        "append-only");
    connection.rollback();
    assertSqlState(() -> sql.update("TRUNCATE ledger.payment_attempts CASCADE"), "LL012", "");
  }

  @Test
  void attemptCompletionCannotRewriteTheRequest() throws SQLException {
    UUID payment = cardPayment(1_000);
    move(payment, "AUTHORIZING", "processor_id = '" + processorA + "'");
    UUID attempt = attempt(payment, processorA, 1, "PENDING");

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_attempts SET outcome = 'SUCCEEDED', completed_at = now(),"
                    + " processor_idempotency_key = 'other' WHERE id = ?",
                attempt),
        "LL104",
        "completed once");
  }

  @Test
  void atMostOneRequestInFlightPerPayment() throws SQLException {
    UUID payment = cardPayment(1_000);
    move(payment, "AUTHORIZING", "processor_id = '" + processorA + "'");
    attempt(payment, processorA, 1, "PENDING");

    assertSqlState(
        () -> attempt(payment, processorA, 2, "PENDING"),
        "23505",
        "payment_attempts_one_pending_key");
  }

  @Test
  void aPaymentEventWithoutItsOutboxEventFailsAtCommit() throws SQLException {
    UUID payment = cardPayment(1_000);
    connection.commit();
    sql.update(
        "INSERT INTO ledger.payment_events (id, payment_id, ledger_id, seq, from_status,"
            + " to_status, cause, principal_api_key_id)"
            + " VALUES (?, ?, ?, 1, NULL, 'CREATED', 'CREATED', ?)",
        UUID.randomUUID(),
        payment,
        ledger,
        SYSTEM_PRINCIPAL);
    assertSqlState(connection::commit, "LL123", "has no outbox event");
  }

  @Test
  void eventsAreAppendOnly() throws SQLException {
    UUID payment = cardPayment(1_000);
    UUID event = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.payment_events (id, payment_id, ledger_id, seq, from_status,"
            + " to_status, cause, principal_api_key_id)"
            + " VALUES (?, ?, ?, 1, NULL, 'CREATED', 'CREATED', ?)",
        event,
        payment,
        ledger,
        SYSTEM_PRINCIPAL);
    sql.publish("payment_events", event, payment, ledger);
    connection.commit();

    assertSqlState(
        () -> sql.update("UPDATE ledger.payment_events SET cause = 'OTHER' WHERE id = ?", event),
        "LL105",
        "append-only");
    connection.rollback();
    assertSqlState(
        () -> sql.update("DELETE FROM ledger.payment_events WHERE id = ?", event),
        "LL105",
        "append-only");
  }

  @Test
  void paymentIdempotencyKeysAreRetained() throws SQLException {
    UUID payment = cardPayment(1_000);
    sql.update(
        "INSERT INTO ledger.payment_idempotency_keys (api_key_id, idempotency_key, operation,"
            + " payment_id, request_fingerprint) VALUES (?, 'key-1', 'CREATE_PAYMENT', ?, ?)",
        SYSTEM_PRINCIPAL,
        payment,
        new byte[32]);
    connection.commit();

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_idempotency_keys SET operation = 'CANCEL_PAYMENT'"
                    + " WHERE idempotency_key = 'key-1'"),
        "LL106",
        "retained");
    connection.rollback();
    assertSqlState(
        () ->
            sql.update(
                "DELETE FROM ledger.payment_idempotency_keys WHERE idempotency_key = 'key-1'"),
        "LL106",
        "retained");
  }

  @Test
  void idempotencyKeyMustReferenceAPayment() throws SQLException {
    sql.update(
        "INSERT INTO ledger.payment_idempotency_keys (api_key_id, idempotency_key, operation,"
            + " payment_id, request_fingerprint) VALUES (?, 'key-2', 'CREATE_PAYMENT', ?, ?)",
        SYSTEM_PRINCIPAL,
        UUID.randomUUID(),
        new byte[32]);

    assertCommitFails("23503", "payment_idempotency_keys_payment_fk");
  }

  @Test
  void merchantsAndProcessorsAreImmutable() throws SQLException {
    assertSqlState(
        () -> sql.update("UPDATE ledger.merchants SET fee_bps = 1 WHERE id = ?", merchant),
        "LL091",
        "immutable");
    connection.rollback();
    assertSqlState(
        () -> sql.update("UPDATE ledger.processors SET priority = 9 WHERE id = ?", processorA),
        "LL091",
        "immutable");
  }

  @Test
  void merchantPayableMustBeACreditLiabilityAllowingNegative() throws SQLException {
    UUID notPayable;
    try (Connection setup = connectAsOwner()) {
      notPayable = new RawLedgerSql(setup).account(ledger, "STRICT", "USD", "CREDIT", false);
    }

    assertSqlState(() -> merchant(sql, notPayable), "LL090", "merchant payable account");
  }

  @Test
  void processorReceivableMustBeADebitAsset() {
    assertSqlState(() -> processor(sql, "RAW-C", payable), "LL090", "processor receivable");
  }

  @Test
  void fenceStateMovesOnlyFromPendingToDoneOrRejected() throws SQLException {
    UUID payment = failedCardPayment();
    sql.update(
        "UPDATE ledger.payment_intents SET fence_state = 'PENDING', version = version + 1"
            + " WHERE id = ?",
        payment);
    sql.update(
        "UPDATE ledger.payment_intents SET fence_state = 'DONE', version = version + 1"
            + " WHERE id = ?",
        payment);

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_intents SET fence_state = 'PENDING',"
                    + " version = version + 1 WHERE id = ?",
                payment),
        "LL108",
        "fence may not move from DONE to PENDING");
  }

  @Test
  void onlyAFailedCardPaymentCanBeFenced() throws SQLException {
    UUID payment = authorizedCardPayment(1_000);

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_intents SET fence_state = 'PENDING',"
                    + " version = version + 1 WHERE id = ?",
                payment),
        "23514",
        "payment_intents_fence_failed_card");
  }

  @Test
  void aFenceMustReuseTheAuthorizationKey() throws SQLException {
    UUID payment = failedCardPayment();
    sql.update(
        "UPDATE ledger.payment_intents SET fence_state = 'PENDING', version = version + 1"
            + " WHERE id = ?",
        payment);

    assertSqlState(
        () -> fence(payment, "pay_" + payment + "_authorize_2", 2),
        "LL108",
        "must reuse an authorization key");
  }

  @Test
  void aFenceNeedsAPendingFenceState() throws SQLException {
    UUID payment = failedCardPayment();

    assertSqlState(
        () -> fence(payment, "pay_" + payment + "_authorize_1", 2),
        "LL108",
        "has no pending fence");
  }

  @Test
  void aFenceOfAFailedAuthorizationCommits() throws SQLException {
    UUID payment = failedCardPayment();
    sql.update(
        "UPDATE ledger.payment_intents SET fence_state = 'PENDING', version = version + 1"
            + " WHERE id = ?",
        payment);
    fence(payment, "pay_" + payment + "_authorize_1", 2);

    assertThatCode(connection::commit).doesNotThrowAnyException();
  }

  @Test
  void anAuthorizedPaymentCarriesItsAuthorizationExpiry() throws SQLException {
    UUID payment = cardPayment(1_000);
    move(payment, "AUTHORIZING", "processor_id = '" + processorA + "'");

    assertSqlState(
        () -> move(payment, "AUTHORIZED", "processor_reference = 'auth-1'"),
        "23514",
        "payment_intents_authorization_expiry");
  }

  @Test
  void aPaymentIsCreatedWithoutAnAuthorizationExpiry() {
    assertSqlState(
        () ->
            sql.update(
                "INSERT INTO ledger.payment_intents (id, ledger_id, merchant_id, method,"
                    + " amount_minor, currency, capture_mode, card_token, status, fee_bps,"
                    + " fee_fixed_minor, created_by_api_key_id, authorization_expires_at)"
                    + " VALUES (?, ?, ?, 'CARD', 1000, 'USD', 'MANUAL', 'tok_visa', 'CREATED',"
                    + " 0, 0, ?, now())",
                UUID.randomUUID(),
                ledger,
                merchant,
                SYSTEM_PRINCIPAL),
        "LL101",
        "created in status CREATED");
  }

  @Test
  void theAuthorizationExpiryIsWrittenOnce() throws SQLException {
    UUID payment = authorizedCardPayment(1_000);

    assertSqlState(
        () ->
            sql.update(
                "UPDATE ledger.payment_intents SET authorization_expires_at ="
                    + " authorization_expires_at + interval '1 day', version = version + 1"
                    + " WHERE id = ?",
                payment),
        "LL101",
        "written once");
  }

  @Test
  void anAuthorizedCardPaymentExpiresAndThenNeverMoves() throws SQLException {
    UUID payment = authorizedCardPayment(1_000);
    move(payment, "EXPIRED", null);

    assertSqlState(() -> move(payment, "CAPTURING", null), "LL101", "may not move from");
  }

  @Test
  void anExpiredCardPaymentCommitsWithoutLedgerEffect() throws SQLException {
    UUID payment = authorizedCardPayment(1_000);
    move(payment, "EXPIRED", null);

    assertThatCode(connection::commit).doesNotThrowAnyException();
  }

  @Test
  void aWalletPaymentAndItsHoldExpireTogether() throws SQLException {
    UUID payment = authorizedWalletPayment(400, "'PAYMENTS'");
    closeHold(holdOf(payment), "EXPIRED");
    move(payment, "EXPIRED", null);

    assertThatCode(connection::commit).doesNotThrowAnyException();
  }

  @Test
  void aWalletPaymentsHoldCannotExpireWithoutThePayment() throws SQLException {
    UUID payment = authorizedWalletPayment(400, "'PAYMENTS'");
    closeHold(holdOf(payment), "EXPIRED");

    assertCommitFails("LL100", "does not match hold");
  }

  @Test
  void aWalletPaymentCannotExpireWithoutItsHold() throws SQLException {
    UUID payment = authorizedWalletPayment(400, "'PAYMENTS'");
    move(payment, "EXPIRED", null);

    assertCommitFails("LL100", "does not match hold");
  }

  @Test
  void aCanceledWalletPaymentNeedsAReleasedHold() throws SQLException {
    UUID payment = authorizedWalletPayment(400, "'PAYMENTS'");
    closeHold(holdOf(payment), "EXPIRED");
    move(payment, "CANCELED", null);

    assertCommitFails("LL100", "does not match hold");
  }

  @Test
  void aWalletPaymentsHoldMustBeManagedByPayments() throws SQLException {
    authorizedWalletPayment(400, "NULL");

    assertCommitFails("LL100", "does not match hold");
  }

  @Test
  void aManagedHoldNeedsAPaymentThatOwnsIt() throws SQLException {
    UUID hold = walletHold(400, "'PAYMENTS'");
    closeHold(hold, "RELEASED");

    assertCommitFails("LL100", "no payment owns it");
  }

  @Test
  void theOwnerOfAHoldIsImmutableAndRestricted() throws SQLException {
    UUID hold = walletHold(400, "NULL");

    assertSqlState(
        () -> sql.update("UPDATE ledger.holds SET managed_by = 'PAYMENTS' WHERE id = ?", hold),
        "LL060",
        "may only move from AUTHORIZED");
  }

  @Test
  void aHoldOwnerIsOnlyPayments() {
    assertSqlState(() -> walletHold(400, "'OTHER'"), "23514", "holds_managed_by_valid");
  }

  private UUID authorizedWalletPayment(long amount, String managedBy) throws SQLException {
    UUID hold = walletHold(amount, managedBy);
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
    sql.update(
        "UPDATE ledger.payment_intents SET status = 'AUTHORIZED', hold_id = ?,"
            + " authorization_expires_at = (SELECT expires_at FROM ledger.holds WHERE id = ?),"
            + " version = version + 1 WHERE id = ?",
        hold,
        hold,
        id);
    return id;
  }

  private UUID walletHold(long amount, String managedBy) throws SQLException {
    UUID authorization = sql.transaction(ledger, "PENDING", "HOLD_AUTHORIZATION", null, EFFECTIVE);
    sql.entry(authorization, ledger, wallet, "USD", "DEBIT", amount, "PENDING", ++version);
    sql.entry(authorization, ledger, payable, "USD", "CREDIT", amount, "PENDING", ++version);
    UUID id = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.holds (id, ledger_id, authorization_transaction_id, source_account_id,"
            + " destination_account_id, currency, authorized_amount_minor, state, expires_at,"
            + " created_by_api_key_id, managed_by)"
            + " VALUES (?, ?, ?, ?, ?, 'USD', ?, 'AUTHORIZED', ?, ?, "
            + managedBy
            + ")",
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

  private UUID holdOf(UUID payment) throws SQLException {
    try (java.sql.PreparedStatement statement =
        connection.prepareStatement("SELECT hold_id FROM ledger.payment_intents WHERE id = ?")) {
      statement.setObject(1, payment);
      try (java.sql.ResultSet rs = statement.executeQuery()) {
        rs.next();
        return rs.getObject(1, UUID.class);
      }
    }
  }

  private void closeHold(UUID hold, String state) throws SQLException {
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

  private UUID capturedCardPayment(long amount) throws SQLException {
    UUID payment = authorizedCardPayment(amount);
    move(payment, "CAPTURING", null);
    capture(payment, amount, 0, capturePosting(amount, amount, 0));
    return payment;
  }

  private UUID refundRow(UUID payment, long amount) throws SQLException {
    return refundRow(sql, payment, amount);
  }

  private UUID refundRow(RawLedgerSql on, UUID payment, long amount) throws SQLException {
    UUID id = UUID.randomUUID();
    on.update(
        "INSERT INTO ledger.payment_refunds (id, payment_id, ledger_id, amount_minor, reason,"
            + " status, created_by_api_key_id) VALUES (?, ?, ?, ?, 'customer request',"
            + " 'PROCESSING', ?)",
        id,
        payment,
        ledger,
        amount,
        SYSTEM_PRINCIPAL);
    return id;
  }

  private UUID refundPosting(long amount, UUID credited) throws SQLException {
    UUID txn = sql.transaction(ledger, "POSTED", "REFUND", null, EFFECTIVE);
    sql.entry(txn, ledger, payable, "USD", "DEBIT", amount, "POSTED", ++version);
    sql.entry(txn, ledger, credited, "USD", "CREDIT", amount, "POSTED", ++version);
    return txn;
  }

  private void succeed(UUID refund, UUID txn) throws SQLException {
    sql.update(
        "UPDATE ledger.payment_refunds SET status = 'SUCCEEDED', refund_transaction_id = ?,"
            + " completed_at = now() WHERE id = ?",
        txn,
        refund);
  }

  private static long countWhere(String query, UUID parameter) throws SQLException {
    try (Connection c = connectAsOwner();
        java.sql.PreparedStatement statement = c.prepareStatement(query)) {
      statement.setObject(1, parameter);
      try (java.sql.ResultSet rs = statement.executeQuery()) {
        rs.next();
        return rs.getLong(1);
      }
    }
  }

  private UUID failedCardPayment() throws SQLException {
    UUID payment = cardPayment(1_000);
    move(payment, "AUTHORIZING", "processor_id = '" + processorA + "'");
    UUID sent = attempt(payment, processorA, 1, "PENDING");
    sql.update(
        "UPDATE ledger.payment_attempts SET outcome = 'UNKNOWN', completed_at = now()"
            + " WHERE id = ?",
        sent);
    move(payment, "AUTH_UNKNOWN", null);
    move(payment, "FAILED", "failure_code = 'PROCESSOR_NO_RECORD'");
    return payment;
  }

  private void fence(UUID payment, String key, int number) throws SQLException {
    sql.update(
        "INSERT INTO ledger.payment_attempts (id, payment_id, processor_id, operation,"
            + " request_kind, processor_idempotency_key, attempt_no, sent_at, outcome)"
            + " VALUES (?, ?, ?, 'FENCE', 'SEND', ?, ?, ?, 'PENDING')",
        UUID.randomUUID(),
        payment,
        processorA,
        key,
        number,
        Timestamp.from(Instant.now()));
  }

  private UUID authorizedCardPayment(long amount) throws SQLException {
    UUID payment = cardPayment(amount);
    move(payment, "AUTHORIZING", "processor_id = '" + processorA + "'");
    move(payment, "AUTHORIZED", "processor_reference = 'auth-1', " + EXPIRES_IN_A_WEEK);
    return payment;
  }

  private UUID cardPayment(long amount) throws SQLException {
    return cardPayment(amount, "tok_visa_ok");
  }

  private UUID cardPayment(long amount, String token) throws SQLException {
    UUID id = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.payment_intents (id, ledger_id, merchant_id, method, amount_minor,"
            + " currency, capture_mode, card_token, status, fee_bps, fee_fixed_minor,"
            + " created_by_api_key_id)"
            + " VALUES (?, ?, ?, 'CARD', ?, 'USD', 'MANUAL', ?, 'CREATED', 300, 0, ?)",
        id,
        ledger,
        merchant,
        amount,
        token,
        SYSTEM_PRINCIPAL);
    return id;
  }

  private void move(UUID payment, String status, String alsoSet) throws SQLException {
    sql.update(
        "UPDATE ledger.payment_intents SET status = ?, version = version + 1"
            + (alsoSet == null ? "" : ", " + alsoSet)
            + " WHERE id = ?",
        status,
        payment);
  }

  private void capture(UUID payment, long captured, long fee, UUID txn) throws SQLException {
    sql.update(
        "UPDATE ledger.payment_intents SET status = 'CAPTURED', captured_amount_minor = ?,"
            + " fee_minor = ?, fee_account_id = ?, capture_transaction_id = ?,"
            + " version = version + 1 WHERE id = ?",
        captured,
        fee,
        feeRevenue,
        txn,
        payment);
  }

  private UUID capturePosting(long gross, long net, long fee) throws SQLException {
    UUID txn = sql.transaction(ledger, "POSTED", "PAYMENT_CAPTURE", null, EFFECTIVE);
    sql.entry(txn, ledger, receivableA, "USD", "DEBIT", gross, "POSTED", ++version);
    sql.entry(txn, ledger, payable, "USD", "CREDIT", net, "POSTED", ++version);
    if (fee > 0) {
      sql.entry(txn, ledger, feeRevenue, "USD", "CREDIT", fee, "POSTED", ++version);
    }
    long imbalance = gross - net - fee;
    if (imbalance != 0) {
      sql.entry(
          txn,
          ledger,
          cash,
          "USD",
          imbalance > 0 ? "CREDIT" : "DEBIT",
          Math.abs(imbalance),
          "POSTED",
          ++version);
    }
    return txn;
  }

  private UUID attempt(UUID payment, UUID processor, int number, String outcome)
      throws SQLException {
    UUID id = UUID.randomUUID();
    sql.update(
        "INSERT INTO ledger.payment_attempts (id, payment_id, processor_id, operation,"
            + " request_kind, processor_idempotency_key, attempt_no, amount_minor, sent_at,"
            + " outcome) VALUES (?, ?, ?, 'AUTHORIZE', 'SEND', ?, ?, 1000, ?, ?)",
        id,
        payment,
        processor,
        "pay_" + payment + "_authorize_1",
        number,
        Timestamp.from(Instant.now()),
        outcome);
    return id;
  }

  private UUID merchant(RawLedgerSql raw, UUID payableAccount) throws SQLException {
    UUID id = UUID.randomUUID();
    raw.update(
        "INSERT INTO ledger.merchants (id, ledger_id, code, name, currency, payable_account_id,"
            + " fee_bps, fee_fixed_minor, created_by_api_key_id)"
            + " VALUES (?, ?, ?, 'Merchant', 'USD', ?, 300, 0, ?)",
        id,
        ledger,
        "M-" + id.toString().substring(0, 8).toUpperCase(),
        payableAccount,
        SYSTEM_PRINCIPAL);
    return id;
  }

  /**
   * A processor of the raw ledger. Its integration gets a code of its own, since integration codes
   * are unique across the database that other tests share.
   */
  private UUID processor(RawLedgerSql raw, String name, UUID receivable) throws SQLException {
    String code =
        name
            + "-"
            + Long.toString(System.nanoTime() % 1_000_000_000L, 36)
                .toUpperCase(java.util.Locale.ROOT);
    raw.update(
        "INSERT INTO ledger.processor_integrations (id, code, base_url, callback_secret_ref,"
            + " enabled, created_by_api_key_id) VALUES (?, ?, 'http://localhost:1', ?, true, ?)"
            + " ON CONFLICT (code) DO NOTHING",
        UUID.randomUUID(),
        code,
        code,
        SYSTEM_PRINCIPAL);
    UUID id = UUID.randomUUID();
    raw.update(
        "INSERT INTO ledger.processors (id, ledger_id, code, integration_id, currency,"
            + " receivable_account_id, priority, enabled, created_by_api_key_id)"
            + " VALUES (?, ?, ?, (SELECT id FROM ledger.processor_integrations WHERE code = ?),"
            + " 'USD', ?, 0, true, ?)",
        id,
        ledger,
        code,
        code,
        receivable,
        SYSTEM_PRINCIPAL);
    return id;
  }

  private UUID feeRevenueAccount(RawLedgerSql raw) throws SQLException {
    UUID id = UUID.randomUUID();
    raw.update(
        "INSERT INTO ledger.accounts (id, ledger_id, code, name, type, normal_balance, currency,"
            + " allow_negative, system_role)"
            + " VALUES (?, ?, 'FEES', 'Fees', 'REVENUE', 'CREDIT', 'USD', true, 'FEE_REVENUE')",
        id,
        ledger);
    raw.update(
        "INSERT INTO ledger.account_balances (account_id, normal_balance, allow_negative)"
            + " VALUES (?, 'CREDIT', true)",
        id);
    return id;
  }

  private void assertCommitFails(String sqlState, String messagePart) {
    assertSqlState(connection::commit, sqlState, messagePart);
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
