package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.domain.ReviewSeverity;
import com.ledgerline.verification.VerificationRun;
import com.ledgerline.verification.VerificationService;
import io.micrometer.core.instrument.MeterRegistry;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.util.ArrayList;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;

/**
 * Each payment check in the verifier detects its own kind of tampering: the database triggers that
 * would reject the change are disabled for that one statement.
 */
class PaymentVerificationIT extends PaymentsApiTest {

  private static final List<String> ENTRY_TRIGGERS =
      List.of(
          "entries entries_immutable",
          "entries entries_transaction_balanced",
          "entries entries_linked_transaction_consistent",
          "entries entries_payment_transaction_consistent");
  private static final List<String> PAYMENT_TRIGGERS =
      List.of(
          "payment_intents payment_intents_lifecycle",
          "payment_intents payment_intents_consistent_with_ledger");

  @Autowired VerificationService verification;
  @Autowired MeterRegistry meters;

  @Test
  void consistentPaymentsVerifyClean() {
    PaymentFixture f = fixture(250, "0.30", "100.00");
    capturedCard(f);
    UUID wallet =
        id(createPayment(key(), walletPayment(f.merchantId(), "10.00", f.wallet(), "AUTOMATIC")));
    assertThat(payment(wallet).path("status").asString()).isEqualTo("CAPTURED");
    UUID canceled =
        id(createPayment(key(), cardPayment(f.merchantId(), "3.00", "tok_visa_ok", "MANUAL")));
    assertThat(cancel(canceled, key()).status()).isEqualTo(201);

    VerificationRun run = verify(f);
    assertThat(run.violations()).isEmpty();
    assertThat(run.warnings()).isEmpty();
  }

  @Test
  void cardCaptureLinesNoLongerMatchingThePaymentAreReported() throws SQLException {
    PaymentFixture f = fixture(250, "0.30", null);
    UUID payment = capturedCard(f);

    tamper(
        ENTRY_TRIGGERS,
        "UPDATE ledger.entries SET amount_minor = amount_minor + 1"
            + " WHERE direction = 'DEBIT' AND transaction_id ="
            + " (SELECT capture_transaction_id FROM ledger.payment_intents WHERE id = ?)",
        payment);

    assertReported(f, "INV-17", "card_capture_posted", "CAPTURE_LINES_MISMATCH", payment);
  }

  @Test
  void captureTransactionThatIsNotAPaymentCaptureIsReported() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID payment = capturedCard(f);

    tamper(
        List.of("ledger_transactions ledger_transactions_immutable"),
        "UPDATE ledger.ledger_transactions SET kind = 'STANDARD' WHERE id ="
            + " (SELECT capture_transaction_id FROM ledger.payment_intents WHERE id = ?)",
        payment);

    assertReported(f, "INV-17", "card_capture_posted", "CAPTURE_TRANSACTION_INVALID", payment);
  }

  @Test
  void paymentTransactionNoPaymentRecordsIsReported() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", "10.00");
    UUID transaction =
        UUID.fromString(
            postTransaction(
                    f.ledger().ledgerId(),
                    admin,
                    key(),
                    transfer(f.account("BANK_CASH"), f.wallet(), "1.00", "USD"))
                .json()
                .path("id")
                .asString());

    tamper(
        List.of("ledger_transactions ledger_transactions_immutable"),
        "UPDATE ledger.ledger_transactions SET kind = 'PAYMENT_CAPTURE' WHERE id = ?",
        transaction);

    VerificationRun run = verify(f);
    assertThat(run.violations())
        .anySatisfy(v -> {
          assertThat(v.invariant()).isEqualTo("INV-16");
          assertThat(v.check()).isEqualTo("effect_only_on_confirmed_outcome");
          assertThat(v.detail())
              .containsEntry("reason", "UNRECORDED_PAYMENT_TRANSACTION")
              .containsEntry("transactionId", transaction.toString());
        });
  }

  @Test
  void authorizationWithoutASuccessfulProcessorAnswerIsReported() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID payment =
        id(createPayment(key(), cardPayment(f.merchantId(), "5.00", "tok_visa_ok", "MANUAL")));
    assertThat(payment(payment).path("status").asString()).isEqualTo("AUTHORIZED");

    tamper(
        List.of("payment_attempts payment_attempts_append_only"),
        "UPDATE ledger.payment_attempts SET outcome = 'DECLINED'"
            + " WHERE payment_id = ? AND operation = 'AUTHORIZE'",
        payment);

    assertReported(
        f, "INV-16", "effect_only_on_confirmed_outcome", "AUTHORIZATION_NOT_CONFIRMED", payment);
  }

  @Test
  void captureWithoutASuccessfulProcessorAnswerIsReported() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID payment = capturedCard(f);

    tamper(
        List.of("payment_attempts payment_attempts_append_only"),
        "UPDATE ledger.payment_attempts SET outcome = 'UNKNOWN'"
            + " WHERE payment_id = ? AND operation = 'CAPTURE'",
        payment);

    assertReported(
        f, "INV-16", "effect_only_on_confirmed_outcome", "CAPTURE_NOT_CONFIRMED", payment);
  }

  @Test
  void attemptSentToAnotherProcessorIsReported() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID payment =
        id(createPayment(key(), cardPayment(f.merchantId(), "5.00", "tok_visa_ok", "MANUAL")));
    assertThat(payment(payment).path("status").asString()).isEqualTo("AUTHORIZED");

    try (Connection owner = connectAsOwner()) {
      owner.setAutoCommit(false);
      execute(
          owner,
          "ALTER TABLE ledger.payment_attempts DROP CONSTRAINT payment_attempts_payment_processor_fk");
      disable(owner, List.of("payment_attempts payment_attempts_append_only"));
      update(
          owner,
          "UPDATE ledger.payment_attempts SET processor_id = ? WHERE payment_id = ?",
          f.simB(),
          payment);
      enable(owner, List.of("payment_attempts payment_attempts_append_only"));
      owner.commit();

      assertReported(f, "INV-18", "processor_never_changes", "ATTEMPT_TO_OTHER_PROCESSOR", payment);

      disable(owner, List.of("payment_attempts payment_attempts_append_only"));
      update(
          owner,
          "UPDATE ledger.payment_attempts SET processor_id = ? WHERE payment_id = ?",
          f.simA(),
          payment);
      enable(owner, List.of("payment_attempts payment_attempts_append_only"));
      execute(
          owner,
          "ALTER TABLE ledger.payment_attempts ADD CONSTRAINT payment_attempts_payment_processor_fk"
              + " FOREIGN KEY (payment_id, processor_id)"
              + " REFERENCES ledger.payment_intents (id, processor_id)");
      owner.commit();
    }
    assertThat(verify(f).violations()).isEmpty();
  }

  @Test
  void walletFeePostingNoLongerMatchingTheFeeIsReported() throws SQLException {
    PaymentFixture f = fixture(250, "0.30", "100.00");
    UUID payment =
        id(createPayment(key(), walletPayment(f.merchantId(), "10.00", f.wallet(), "AUTOMATIC")));
    assertThat(payment(payment).path("status").asString()).isEqualTo("CAPTURED");

    tamper(
        ENTRY_TRIGGERS,
        "UPDATE ledger.entries SET amount_minor = amount_minor + 1"
            + " WHERE direction = 'CREDIT' AND transaction_id ="
            + " (SELECT fee_transaction_id FROM ledger.payment_intents WHERE id = ?)",
        payment);

    assertReported(f, "INV-19", "wallet_payment_matches_hold", "FEE_LINES_MISMATCH", payment);
  }

  @Test
  void walletPaymentWhoseHoldWasReleasedBehindItIsReported() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", "100.00");
    UUID payment =
        id(createPayment(key(), walletPayment(f.merchantId(), "10.00", f.wallet(), "MANUAL")));
    assertThat(payment(payment).path("status").asString()).isEqualTo("AUTHORIZED");

    tamper(
        List.of(
            "holds holds_lifecycle",
            "holds holds_consistent_with_transactions",
            "holds holds_managed_consistent_with_payment"),
        "UPDATE ledger.holds SET authorized_amount_minor = authorized_amount_minor + 1"
            + " WHERE id = (SELECT hold_id FROM ledger.payment_intents WHERE id = ?)",
        payment);

    assertReported(f, "INV-19", "wallet_payment_matches_hold", "HOLD_MISMATCH", payment);
  }

  @Test
  void paymentInFlightPastTheRecoveryThresholdIsAWarningNotAViolation() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID payment =
        id(createPayment(key(), cardPayment(f.merchantId(), "5.00", "tok_visa_ok", "MANUAL")));

    tamper(
        PAYMENT_TRIGGERS,
        "UPDATE ledger.payment_intents SET status = 'CAPTURING',"
            + " updated_at = now() - interval '1 hour' WHERE id = ?",
        payment);

    VerificationRun run = verify(f);
    assertThat(run.violations()).isEmpty();
    assertThat(run.warnings())
        .singleElement()
        .satisfies(w -> {
          assertThat(w.check()).isEqualTo("payment_in_flight_overdue");
          assertThat(w.severity()).isEqualTo(ReviewSeverity.MEDIUM);
          assertThat(w.detail())
              .containsEntry("paymentId", payment.toString())
              .containsEntry("status", "CAPTURING");
        });
  }

  @Test
  void paymentInFlightPastTheEscalationThresholdIsAHighSeverityWarning() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID medium =
        id(createPayment(key(), cardPayment(f.merchantId(), "5.00", "tok_visa_ok", "MANUAL")));
    UUID high =
        id(createPayment(key(), cardPayment(f.merchantId(), "6.00", "tok_visa_ok", "MANUAL")));
    long highBefore = reviewItems(ReviewSeverity.HIGH);
    long mediumBefore = reviewItems(ReviewSeverity.MEDIUM);

    tamper(
        PAYMENT_TRIGGERS,
        "UPDATE ledger.payment_intents SET status = 'CAPTURING',"
            + " updated_at = now() - interval '1 hour' WHERE id = ?",
        medium);
    tamper(
        PAYMENT_TRIGGERS,
        "UPDATE ledger.payment_intents SET status = 'CANCELING',"
            + " updated_at = now() - interval '3 hours' WHERE id = ?",
        high);

    VerificationRun run = verify(f);
    assertThat(run.violations()).isEmpty();
    assertThat(run.warnings())
        .filteredOn(w -> w.check().equals("payment_in_flight_overdue"))
        .extracting(
            w -> w.detail().get("paymentId") + ":" + w.detail().get("reason") + ":" + w.severity())
        .containsExactlyInAnyOrder(medium + ":OVERDUE:MEDIUM", high + ":ESCALATED:HIGH");
    assertThat(reviewItems(ReviewSeverity.HIGH)).isGreaterThanOrEqualTo(highBefore + 1);
    assertThat(reviewItems(ReviewSeverity.MEDIUM)).isGreaterThanOrEqualTo(mediumBefore + 1);
  }

  private static final List<String> REFUND_TRIGGERS =
      List.of(
          "payment_refunds payment_refunds_lifecycle",
          "payment_refunds payment_refunds_consistent_with_payment");

  @Test
  void refundsAndExpiriesVerifyClean() {
    PaymentFixture f = fixture(250, "0.30", "100.00");
    UUID card = capturedCard(f);
    assertThat(refund(card, key(), "5.00").status()).isEqualTo(201);
    UUID wallet =
        id(createPayment(key(), walletPayment(f.merchantId(), "10.00", f.wallet(), "AUTOMATIC")));
    assertThat(refund(wallet, key(), "10.00").status()).isEqualTo(201);

    VerificationRun run = verify(f);
    assertThat(run.violations()).isEmpty();
    assertThat(run.warnings()).isEmpty();
  }

  @Test
  void refundsExceedingTheCapturedAmountAreReported() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID payment = capturedCard(f);
    UUID refundId = id(refund(payment, key(), "5.00"));

    tamper(
        REFUND_TRIGGERS,
        "UPDATE ledger.payment_refunds SET amount_minor = 2001 WHERE id = ?",
        refundId);

    assertReported(f, "INV-21", "refunds_within_captured", "REFUNDS_EXCEED_CAPTURED", payment);
  }

  @Test
  void aPaymentStatusNotFollowingItsRefundsIsReported() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID payment = capturedCard(f);

    tamper(
        PAYMENT_TRIGGERS,
        "UPDATE ledger.payment_intents SET status = 'REFUNDED' WHERE id = ?",
        payment);

    assertReported(
        f, "INV-21", "refunds_within_captured", "STATUS_NOT_DERIVED_FROM_REFUNDS", payment);
  }

  @Test
  void aSucceededRefundWithoutItsRefundPostingIsReported() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID payment = capturedCard(f);
    UUID refundId = id(refund(payment, key(), "5.00"));
    UUID refundTransaction = refundTransactionOf(refundId);

    tamper(
        REFUND_TRIGGERS,
        "UPDATE ledger.payment_refunds SET refund_transaction_id ="
            + " (SELECT capture_transaction_id FROM ledger.payment_intents WHERE id = ?)"
            + " WHERE id = ?",
        payment,
        refundId);

    assertSubjectReported(
        f,
        "INV-22",
        "refund_effect_only_when_confirmed",
        "REFUND_POSTING_MISMATCH",
        "refundId",
        refundId);
    assertSubjectReported(
        f,
        "INV-22",
        "refund_effect_only_when_confirmed",
        "UNRECORDED_REFUND_TRANSACTION",
        "transactionId",
        refundTransaction);
  }

  @Test
  void aRefundPostingForARefundThatDidNotSucceedIsRejectedEvenWithTriggersDisabled()
      throws SQLException {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID payment = capturedCard(f);
    UUID refundId = id(refund(payment, key(), "5.00"));

    assertThatThrownBy(() ->
            tamper(
                REFUND_TRIGGERS,
                "UPDATE ledger.payment_refunds SET status = 'FAILED' WHERE id = ?",
                refundId))
        .isInstanceOf(SQLException.class)
        .hasMessageContaining("payment_refunds_transaction_on_success");

    assertThat(verify(f).violations()).isEmpty();
  }

  @Test
  void aWalletPaymentAuthorizedOverAnExpiredHoldIsReported() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", "100.00");
    UUID payment =
        id(createPayment(key(), walletPayment(f.merchantId(), "10.00", f.wallet(), "MANUAL")));

    tamper(
        List.of(
            "holds holds_lifecycle",
            "holds holds_consistent_with_transactions",
            "holds holds_managed_consistent_with_payment"),
        "UPDATE ledger.holds SET state = 'EXPIRED', closed_at = now(),"
            + " closed_by_api_key_id = '00000000-0000-0000-0000-000000000000'"
            + " WHERE id = (SELECT hold_id FROM ledger.payment_intents WHERE id = ?)",
        payment);

    assertReported(
        f, "INV-25", "wallet_payment_state_matches_hold", "HOLD_STATE_MISMATCH", payment);
  }

  @Test
  void callbacksNeedingReviewAreWarningsNotViolations() throws Exception {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID payment = capturedCard(f);
    long criticalBefore = reviewItems(ReviewSeverity.CRITICAL);
    long highBefore = reviewItems(ReviewSeverity.HIGH);
    long mediumBefore = reviewItems(ReviewSeverity.MEDIUM);
    UUID conflict = callbackRow("now()");
    UUID unmatched = callbackRow("now()");
    UUID pending = callbackRow("now()");
    try (Connection owner = connectAsOwner()) {
      update(
          owner,
          "UPDATE ledger.processor_callbacks SET status = 'CONFLICT', processed_at = now(),"
              + " payment_id = ? WHERE id = ?",
          payment,
          conflict);
      update(
          owner,
          "UPDATE ledger.processor_callbacks SET status = 'UNMATCHED', processed_at = now()"
              + " WHERE id = ?",
          unmatched);
    }
    Thread.sleep(2_100);

    VerificationRun run = verify(f);

    assertThat(run.violations()).isEmpty();
    assertThat(run.warnings())
        .filteredOn(w -> w.check().equals("callback_needs_review"))
        .extracting(
            w -> w.detail().get("callbackId") + ":" + w.detail().get("reason") + ":" + w.severity())
        .containsExactly(conflict + ":CONFLICT:CRITICAL");

    Response review = get("/v1/processor-integrations/SIM-A/review-items", admin);
    assertThat(review.status()).as(review.text()).isEqualTo(200);
    List<String> items = new ArrayList<>();
    review
        .json()
        .path("items")
        .forEach(i ->
            items.add(
                i.path("callbackId").asString()
                    + ":"
                    + i.path("reason").asString()
                    + ":"
                    + i.path("severity").asString()));
    assertThat(items)
        .contains(unmatched + ":UNMATCHED:HIGH", pending + ":PENDING:MEDIUM")
        .noneMatch(item -> item.startsWith(conflict.toString()));

    assertThat(reviewItems(ReviewSeverity.CRITICAL)).isEqualTo(criticalBefore + 1);
    assertThat(reviewItems(ReviewSeverity.HIGH)).isGreaterThanOrEqualTo(highBefore + 1);
    assertThat(reviewItems(ReviewSeverity.MEDIUM)).isGreaterThanOrEqualTo(mediumBefore + 1);
    String scrape = get("/actuator/prometheus", admin).text();
    assertThat(scrape)
        .contains("ledger_review_items{severity=\"CRITICAL\"}")
        .contains("ledger_review_items{severity=\"HIGH\"}")
        .contains("ledger_review_items{severity=\"MEDIUM\"}");
  }

  private long reviewItems(ReviewSeverity severity) {
    return (long)
        meters.get("ledger.review.items").tag("severity", severity.name()).gauge().value();
  }

  @Test
  void aFailedAuthorizationWithAnUnconfirmedFenceIsAWarning() throws SQLException {
    PaymentFixture f = fixture(0, "0.00", null);
    UUID payment =
        id(createPayment(key(), cardPayment(f.merchantId(), "5.00", "tok_visa_ok", "MANUAL")));

    tamper(
        PAYMENT_TRIGGERS,
        "UPDATE ledger.payment_intents SET status = 'FAILED', fence_state = 'PENDING',"
            + " failure_code = 'PROCESSOR_NO_RECORD',"
            + " authorization_expires_at = NULL, updated_at = now() - interval '1 hour'"
            + " WHERE id = ?",
        payment);

    VerificationRun run = verify(f);
    assertThat(run.warnings())
        .anySatisfy(w -> {
          assertThat(w.check()).isEqualTo("fence_not_confirmed");
          assertThat(w.severity()).isEqualTo(ReviewSeverity.HIGH);
          assertThat(w.detail()).containsEntry("paymentId", payment.toString());
        });
  }

  private static UUID refundTransactionOf(UUID refundId) throws SQLException {
    try (Connection owner = connectAsOwner();
        PreparedStatement statement =
            owner.prepareStatement(
                "SELECT refund_transaction_id FROM ledger.payment_refunds WHERE id = ?")) {
      statement.setObject(1, refundId);
      try (var rs = statement.executeQuery()) {
        assertThat(rs.next()).isTrue();
        UUID transaction = rs.getObject(1, UUID.class);
        assertThat(transaction).as("transaction of refund " + refundId).isNotNull();
        return transaction;
      }
    }
  }

  private static UUID callbackRow(String receivedAt) throws SQLException {
    UUID id = UUID.randomUUID();
    try (Connection owner = connectAsOwner()) {
      update(
          owner,
          "INSERT INTO ledger.processor_callbacks (id, processor_code, integration_id,"
              + " processor_event_id, signature_verified, raw_body, status, received_at)"
              + " VALUES (?, 'SIM-A', (SELECT id FROM ledger.processor_integrations"
              + " WHERE code = 'SIM-A'), ?, true, '{}', 'PENDING', "
              + receivedAt
              + ")",
          id,
          "evt_" + id);
    }
    return id;
  }

  private void assertSubjectReported(
      PaymentFixture f,
      String invariant,
      String check,
      String reason,
      String subjectType,
      UUID subject) {
    assertThat(verify(f).violations())
        .anySatisfy(v -> {
          assertThat(v.invariant()).isEqualTo(invariant);
          assertThat(v.check()).isEqualTo(check);
          assertThat(v.detail())
              .containsEntry("reason", reason)
              .containsEntry(subjectType, subject.toString());
        });
  }

  private UUID capturedCard(PaymentFixture f) {
    UUID payment =
        id(createPayment(key(), cardPayment(f.merchantId(), "20.00", "tok_visa_ok", "AUTOMATIC")));
    assertThat(payment(payment).path("status").asString()).isEqualTo("CAPTURED");
    return payment;
  }

  private VerificationRun verify(PaymentFixture f) {
    return verification.run(
        LedgerId.of(f.ledger().ledgerId()), VerificationRun.Trigger.ON_DEMAND, null);
  }

  private void assertReported(
      PaymentFixture f, String invariant, String check, String reason, UUID payment) {
    assertThat(verify(f).violations())
        .anySatisfy(v -> {
          assertThat(v.invariant()).isEqualTo(invariant);
          assertThat(v.check()).isEqualTo(check);
          assertThat(v.detail())
              .containsEntry("reason", reason)
              .containsEntry("paymentId", payment.toString());
        });
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }

  private static void tamper(List<String> triggers, String sql, Object... params)
      throws SQLException {
    try (Connection owner = connectAsOwner()) {
      owner.setAutoCommit(false);
      disable(owner, triggers);
      update(owner, sql, params);
      enable(owner, triggers);
      owner.commit();
    }
  }

  private static void update(Connection connection, String sql, Object... params)
      throws SQLException {
    try (PreparedStatement statement = connection.prepareStatement(sql)) {
      for (int i = 0; i < params.length; i++) {
        statement.setObject(i + 1, params[i]);
      }
      assertThat(statement.executeUpdate()).isPositive();
    }
  }

  private static void disable(Connection connection, List<String> triggers) throws SQLException {
    for (String trigger : triggers) {
      String[] parts = trigger.split(" ");
      execute(connection, "ALTER TABLE ledger." + parts[0] + " DISABLE TRIGGER " + parts[1]);
    }
  }

  private static void enable(Connection connection, List<String> triggers) throws SQLException {
    for (String trigger : triggers) {
      String[] parts = trigger.split(" ");
      execute(connection, "ALTER TABLE ledger." + parts[0] + " ENABLE TRIGGER " + parts[1]);
    }
  }

  private static void execute(Connection connection, String sql) throws SQLException {
    try (var statement = connection.createStatement()) {
      statement.execute(sql);
    }
  }
}
