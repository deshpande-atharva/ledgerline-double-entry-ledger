package com.ledgerline.payouts;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payments.domain.ReviewSeverity;
import com.ledgerline.verification.VerificationRun;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.LocalDate;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.Test;

/**
 * The verifier's payout checks find tampering that the database would have refused: each test
 * changes payout data as the schema owner with the enforcing triggers disabled for that change
 * only, then runs the verifier.
 */
class PayoutVerificationIT extends PayoutTestSupport {

  private static final String PO_V = "PO-V";

  private Setup setup;
  private UUID capture;
  private UUID payoutId;
  private LocalDate date;

  private void createOnePayout() {
    setup = setUp(PO_V, SIM_A, "USD", 0, "0");
    dailySettings(setup.merchantId(), 2, "1.00", "USD");
    capture = captureTransaction(capturedCard(setup.merchantId(), "12.00", "USD"));
    settle(PO_V, setup.ledgerId(), "USD", List.of(capture));
    date = lastBusinessDay();
    assemble(setup.ledgerId(), "USD", date);
    payoutId =
        UUID.fromString(
            text("SELECT id::text FROM ledger.payouts WHERE merchant_id = ?", setup.merchantId()));
    assertVerifiesClean(setup.ledgerId());
  }

  private static void tamper(List<String> triggers, String... statements) throws SQLException {
    try (Connection owner = connectAsOwner();
        Statement statement = owner.createStatement()) {
      owner.setAutoCommit(false);
      for (String trigger : triggers) {
        String[] parts = trigger.split(" ");
        statement.execute("ALTER TABLE ledger." + parts[0] + " DISABLE TRIGGER " + parts[1]);
      }
      for (String sql : statements) {
        statement.execute(sql);
      }
      for (String trigger : triggers) {
        String[] parts = trigger.split(" ");
        statement.execute("ALTER TABLE ledger." + parts[0] + " ENABLE TRIGGER " + parts[1]);
      }
      owner.commit();
    }
  }

  private VerificationRun verify() {
    return verification.run(LedgerId.of(setup.ledgerId()), VerificationRun.Trigger.ON_DEMAND, null);
  }

  private void assertReported(String invariant, String check, String reason) {
    assertThat(verify().violations())
        .anySatisfy(v -> {
          assertThat(v.invariant()).isEqualTo(invariant);
          assertThat(v.check()).isEqualTo(check);
          assertThat(v.detail()).containsEntry("reason", reason);
        });
  }

  @Test
  void aSourceInTwoActivePayoutsIsReported() throws SQLException {
    createOnePayout();
    String duplicate =
        "INSERT INTO ledger.payout_items (id, payout_id, source_transaction_id, movement,"
            + " merchant_amount_minor, active)"
            + " SELECT gen_random_uuid(), payout_id, source_transaction_id, movement,"
            + " merchant_amount_minor, true FROM ledger.payout_items WHERE payout_id = '"
            + payoutId
            + "'";
    List<String> triggers =
        List.of("payout_items payout_items_guard", "payout_items payout_items_consistent");
    tamper(triggers, "DROP INDEX ledger.payout_items_one_active_per_source", duplicate);
    try {
      assertReported("INV-39", "one_active_payout_per_source", "SOURCE_IN_2_ACTIVE_PAYOUTS");
    } finally {
      tamper(
          triggers,
          "DELETE FROM ledger.payout_items WHERE payout_id = '"
              + payoutId
              + "' AND id <> (SELECT min(id::text)::uuid FROM ledger.payout_items"
              + " WHERE payout_id = '"
              + payoutId
              + "')",
          "CREATE UNIQUE INDEX payout_items_one_active_per_source"
              + " ON ledger.payout_items (source_transaction_id) WHERE active");
    }
    assertVerifiesClean(setup.ledgerId());
  }

  @Test
  void aPayoutThatDiffersFromItsItemsIsReported() throws SQLException {
    createOnePayout();
    tamper(
        List.of("payouts payouts_guard", "payouts payouts_consistent"),
        "UPDATE ledger.payouts SET item_count = item_count + 1 WHERE id = '" + payoutId + "'");

    VerificationRun run = verify();
    assertThat(run.violations())
        .extracting(v -> v.check())
        .contains("payout_matches_items")
        .doesNotContain("payout_posting_matches_payout", "merchant_payable_equation");
    assertReported("INV-40", "payout_matches_items", "PAYOUT_DIFFERS_FROM_ITEMS");
  }

  @Test
  void aPayoutRecordingTheWrongTransactionIsReportedWithTheOrphan() throws SQLException {
    createOnePayout();
    tamper(
        List.of("payouts payouts_guard", "payouts payouts_consistent"),
        "UPDATE ledger.payouts SET payout_transaction_id = '"
            + capture
            + "' WHERE id = '"
            + payoutId
            + "'");

    assertReported("INV-40", "payout_posting_matches_payout", "POSTING_DIFFERS_FROM_PAYOUT");
    assertReported("INV-40", "payout_posting_matches_payout", "TRANSACTION_WITHOUT_PAYOUT");
  }

  @Test
  void aMerchantPayableThatDiffersFromItsMovementsAndPayoutsIsReported() throws SQLException {
    createOnePayout();
    tamper(
        List.of(),
        "UPDATE ledger.account_balances SET posted_credits = posted_credits + 100"
            + " WHERE account_id = '"
            + merchantPayable(setup)
            + "'");

    assertReported("INV-41", "merchant_payable_equation", "PAYABLE_DIFFERS_FROM_MOVEMENTS");
  }

  @Test
  void anInTransitBalanceThatDiffersFromLivePayoutsIsReported() throws SQLException {
    createOnePayout();
    tamper(
        List.of(),
        "UPDATE ledger.account_balances SET posted_credits = posted_credits + 100"
            + " WHERE account_id = '"
            + inTransit(setup)
            + "'");

    assertReported("INV-42", "payouts_in_transit_equation", "IN_TRANSIT_DIFFERS_FROM_PAYOUTS");
  }

  @Test
  void aFileThatDiffersFromItsPayoutsIsReported() throws SQLException {
    createOnePayout();
    assertThat(launchFile(setup.ledgerId(), "USD", date).status()).isEqualTo("COMPLETED");
    assertVerifiesClean(setup.ledgerId());
    tamper(
        List.of("payout_files payout_files_immutable"),
        "UPDATE ledger.payout_files SET total_minor = total_minor + 1 WHERE id ="
            + " (SELECT payout_file_id FROM ledger.payouts WHERE id = '"
            + payoutId
            + "')");

    assertReported("INV-43", "payout_file_matches_payouts", "FILE_DIFFERS_FROM_PAYOUTS");
  }

  @Test
  void aPayoutSubmittedPastTheThresholdIsAHighSeverityReviewItem() throws SQLException {
    createOnePayout();
    assertThat(launchFile(setup.ledgerId(), "USD", date).status()).isEqualTo("COMPLETED");
    tamper(
        List.of("payouts payouts_guard", "payouts payouts_consistent"),
        "UPDATE ledger.payouts SET submitted_at = now() - interval '4 days' WHERE id = '"
            + payoutId
            + "'");

    VerificationRun run = verify();
    assertThat(run.violations()).isEmpty();
    assertThat(run.warnings())
        .singleElement()
        .satisfies(w -> {
          assertThat(w.check()).isEqualTo(ReviewSeverity.PAYOUT_SUBMITTED_OVERDUE);
          assertThat(w.severity()).isEqualTo(ReviewSeverity.HIGH);
          assertThat(w.detail())
              .containsEntry("payoutId", payoutId.toString())
              .containsEntry("reason", "NO_OUTCOME_PAST_THRESHOLD");
        });
  }

  @Test
  void eligibleItemsUnpaidPastTheirPayoutDateAreAHighSeverityReviewItem() throws SQLException {
    setup = setUp(PO_V, SIM_A, "USD", 0, "0");
    dailySettings(setup.merchantId(), 2, "1.00", "USD");
    capture = captureTransaction(capturedCard(setup.merchantId(), "7.00", "USD"));
    settle(PO_V, setup.ledgerId(), "USD", List.of(capture));
    assertThat(verify().warnings()).isEmpty();

    tamper(
        List.of("settlement_batches settlement_batches_guard"),
        "UPDATE ledger.settlement_batches SET closed_at = closed_at - interval '10 days'"
            + " WHERE ledger_id = '"
            + setup.ledgerId()
            + "'");

    VerificationRun run = verify();
    assertThat(run.violations()).isEmpty();
    assertThat(run.warnings())
        .filteredOn(w -> w.check().equals(ReviewSeverity.DEPOSIT_NOT_RECONCILED))
        .singleElement()
        .satisfies(w ->
            assertThat(w.detail()).containsEntry("reason", "NO_MATCHED_DEPOSIT_PAST_THRESHOLD"));
    assertThat(run.warnings())
        .filteredOn(w -> !w.check().equals(ReviewSeverity.DEPOSIT_NOT_RECONCILED))
        .singleElement()
        .satisfies(w -> {
          assertThat(w.check()).isEqualTo(ReviewSeverity.PAYOUT_ITEMS_OVERDUE);
          assertThat(w.severity()).isEqualTo(ReviewSeverity.HIGH);
          assertThat(w.detail())
              .containsEntry("merchantId", setup.merchantId().toString())
              .containsEntry("items", "1")
              .containsEntry("eligibleMinor", "700")
              .containsEntry("reason", "UNPAID_PAST_PAYOUT_DATE");
        });

    dailySettings(setup.merchantId(), 2, "8.00", "USD");
    assertThat(verify().warnings())
        .extracting(w -> w.check())
        .containsExactly(ReviewSeverity.DEPOSIT_NOT_RECONCILED);
  }
}
