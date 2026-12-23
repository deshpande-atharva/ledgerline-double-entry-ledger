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

  private Connection connection;
  private RawLedgerSql sql;
  private UUID ledger;
  private UUID payable;
  private UUID receivableA;
  private UUID feeRevenue;
  private UUID cash;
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
      feeRevenue = feeRevenueAccount(raw);
      merchant = merchant(raw, payable);
      processorA = processor(raw, "SIM-A", receivableA);
      processorB = processor(raw, "SIM-B", receivableB);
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
    move(payment, "AUTHORIZED", "processor_reference = 'auth-1'");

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
  void refundKindIsReserved() {
    assertSqlState(
        () -> sql.transaction(ledger, "POSTED", "REFUND", null, EFFECTIVE),
        "23514",
        "ledger_transactions_refund_reserved");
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
    assertSqlState(() -> processor(sql, "SIM-C", payable), "LL090", "processor receivable");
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
    move(payment, "AUTHORIZED", "processor_reference = 'auth-1'");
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

  private UUID processor(RawLedgerSql raw, String code, UUID receivable) throws SQLException {
    UUID id = UUID.randomUUID();
    raw.update(
        "INSERT INTO ledger.processors (id, ledger_id, code, base_url, currency,"
            + " receivable_account_id, priority, enabled, created_by_api_key_id)"
            + " VALUES (?, ?, ?, 'http://localhost:1', 'USD', ?, 0, true, ?)",
        id,
        ledger,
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
