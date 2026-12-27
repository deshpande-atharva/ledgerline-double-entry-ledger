package com.ledgerline.reconciliation;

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
import tools.jackson.databind.JsonNode;

/**
 * The verifier's reconciliation checks find tampering that the database would have refused: each
 * test changes reconciliation data as the schema owner with the enforcing triggers disabled for
 * that change only, then runs the verifier.
 */
class ReconciliationVerificationIT extends ReconciliationTestSupport {

  private static final String RV_A = "RV-A";

  private Setup setup;
  private UUID capture;
  private UUID batch;
  private LocalDate date;
  private UUID file;

  private void settleOneCapture() {
    setup = setUp(RV_A, SIM_A, "USD", 0, "0");
    capture = captureTransaction(capturedCard(setup, "40.00", "USD"));
    settle(RV_A, setup.ledgerId(), "USD", List.of(capture));
    date = settlementDateOf(List.of(capture));
    batch =
        UUID.fromString(
            text(
                "SELECT id::text FROM ledger.settlement_batches WHERE ledger_id = ?",
                setup.ledgerId()));
  }

  private String ref(int n) {
    return "RV" + setup.ledgerId().toString().substring(0, 8) + "-" + n;
  }

  private void reconcileOneStatement() {
    settleOneCapture();
    long net =
        Long.parseLong(
            text("SELECT net_minor::text FROM ledger.settlement_batches WHERE id = ?", batch));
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
                    date + "," + ref(1) + ",SETTLEMENT," + net + "," + depositReference(RV_A, date),
                    date + "," + ref(2) + ",SERVICE ACCOUNT FEE,-300,FEE",
                    date + "," + ref(3) + ",UNKNOWN CREDIT,900,")));
    assertThat(uploaded.path("status").asString()).as(uploaded.toString()).isEqualTo("RECONCILED");
    file = fileId(uploaded);
    assertThat(verify().violations()).isEmpty();
  }

  private UUID line(String classification) {
    return UUID.fromString(
        text(
            "SELECT id::text FROM ledger.bank_statement_lines WHERE file_id = ?"
                + " AND classification = '"
                + classification
                + "'",
            file));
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

  private static void assertReported(
      VerificationRun run, String invariant, String check, String reason) {
    assertThat(run.violations())
        .anySatisfy(v -> {
          assertThat(v.invariant()).isEqualTo(invariant);
          assertThat(v.check()).isEqualTo(check);
          assertThat(v.detail()).containsEntry("reason", reason);
        });
  }

  @Test
  void aChangedDepositLineBreaksTheClearingBankCashAndLineChecks() throws SQLException {
    reconcileOneStatement();
    tamper(
        List.of("bank_statement_lines bank_statement_lines_guarded"),
        "UPDATE ledger.bank_statement_lines SET amount_minor = amount_minor + 1 WHERE id = '"
            + line("DEPOSIT_MATCHED")
            + "'");

    VerificationRun run = verify();
    assertReported(
        run, "INV-44", "settlement_clearing_equation", "CLEARING_DIFFERS_FROM_UNDEPOSITED_BATCHES");
    assertReported(
        run, "INV-45", "bank_cash_matches_statement_lines", "BANK_CASH_DIFFERS_FROM_MATCHED_LINES");
    assertReported(
        run, "INV-46", "bank_transaction_has_one_line", "BANK_TRANSACTION_DIFFERS_FROM_LINE");
  }

  @Test
  void aBankTransactionDetachedFromItsLineIsReported() throws SQLException {
    reconcileOneStatement();
    tamper(
        List.of(
            "bank_statement_lines bank_statement_lines_guarded",
            "bank_statement_lines bank_statement_lines_transaction_consistent"),
        "UPDATE ledger.bank_statement_lines SET classification = 'UNEXPLAINED_FEE',"
            + " transaction_id = NULL WHERE id = '"
            + line("FEE_MATCHED")
            + "'");

    VerificationRun run = verify();
    assertReported(
        run, "INV-45", "bank_cash_matches_statement_lines", "BANK_CASH_DIFFERS_FROM_MATCHED_LINES");
    assertReported(run, "INV-46", "bank_transaction_has_one_line", "BANK_TRANSACTION_NOT_ONE_LINE");
  }

  @Test
  void aBatchDepositMatchedTwiceIsReported() throws SQLException {
    reconcileOneStatement();
    UUID duplicate = UUID.randomUUID();
    try {
      tamper(
          List.of(
              "bank_statement_lines bank_statement_lines_guarded",
              "bank_statement_lines bank_statement_lines_subject_recorded"),
          "DROP INDEX ledger.bank_statement_lines_one_deposit_per_batch",
          "INSERT INTO ledger.bank_statement_lines (id, file_id, line_no, value_date,"
              + " bank_reference, description, amount_minor, counterparty_reference,"
              + " classification, matched_batch_id, transaction_id, classified_at,"
              + " rule_set_version)"
              + " SELECT '%s', file_id, 99, value_date, bank_reference, description,"
                  .formatted(duplicate)
              + " amount_minor, counterparty_reference, classification, matched_batch_id,"
              + " '%s', classified_at, rule_set_version FROM ledger.bank_statement_lines WHERE id = '%s'"
                  .formatted(capture, line("DEPOSIT_MATCHED")));

      VerificationRun run = verify();
      assertThat(run.violations())
          .anySatisfy(v -> {
            assertThat(v.invariant()).isEqualTo("INV-47");
            assertThat(v.check()).isEqualTo("subject_matched_once");
            assertThat(v.detail())
                .containsEntry("reason", "MATCHED_MORE_THAN_ONCE")
                .containsEntry("subjectType", "SETTLEMENT_BATCH")
                .containsEntry("subjectId", batch.toString())
                .containsEntry("lines", "2");
          });
    } finally {
      tamper(
          List.of("bank_statement_lines bank_statement_lines_guarded"),
          "DELETE FROM ledger.bank_statement_lines WHERE id = '" + duplicate + "'",
          "CREATE UNIQUE INDEX IF NOT EXISTS bank_statement_lines_one_deposit_per_batch"
              + " ON ledger.bank_statement_lines (matched_batch_id)"
              + " WHERE matched_batch_id IS NOT NULL");
    }
  }

  @Test
  void anUnclassifiedLineOfAReconciledFileIsReported() throws SQLException {
    reconcileOneStatement();
    tamper(
        List.of("bank_statement_lines bank_statement_lines_guarded"),
        "UPDATE ledger.bank_statement_lines SET classification = NULL, classified_at = NULL,"
            + " rule_set_version = NULL"
            + " WHERE id = '"
            + line("UNEXPECTED_CREDIT")
            + "'");

    assertReported(
        verify(),
        "INV-48",
        "reconciled_file_fully_classified",
        "RECONCILED_FILE_NOT_FULLY_CLASSIFIED");
  }

  @Test
  void aStagedLineOfARejectedFileIsReported() throws SQLException {
    settleOneCapture();
    String content =
        statement("USD", date, 0, List.of(date + "," + ref(1) + ",SETTLEMENT,100,"))
            .replace("T,1,100,0,100", "T,1,100,0,101");
    JsonNode rejected = uploaded(setup.ledgerId(), "BANK_STATEMENT", BANK, content);
    assertThat(rejected.path("status").asString()).isEqualTo("REJECTED");
    assertThat(verify().violations()).isEmpty();

    tamper(
        List.of("bank_statement_lines bank_statement_lines_guarded"),
        "INSERT INTO ledger.bank_statement_lines (id, file_id, line_no, value_date,"
            + " bank_reference, description, amount_minor, counterparty_reference)"
            + " VALUES (gen_random_uuid(), '%s', 1, '%s', 'X', '', 100, '')"
                .formatted(fileId(rejected), date));

    assertReported(
        verify(), "INV-48", "reconciled_file_fully_classified", "REJECTED_FILE_HAS_LINES");
  }

  @Test
  void anUndepositedBatchPastTheThresholdIsAHighSeverityReviewItem() throws SQLException {
    settleOneCapture();
    assertThat(verify().warnings())
        .extracting(w -> w.check())
        .doesNotContain(ReviewSeverity.DEPOSIT_NOT_RECONCILED);
    tamper(
        List.of("settlement_batches settlement_batches_guard"),
        "UPDATE ledger.settlement_batches SET closed_at = now() - interval '4 days'"
            + " WHERE id = '"
            + batch
            + "'");

    VerificationRun run = verify();
    assertThat(run.violations()).isEmpty();
    assertThat(run.warnings())
        .filteredOn(w -> w.check().equals(ReviewSeverity.DEPOSIT_NOT_RECONCILED))
        .singleElement()
        .satisfies(w -> {
          assertThat(w.severity()).isEqualTo(ReviewSeverity.HIGH);
          assertThat(w.detail())
              .containsEntry("batchId", batch.toString())
              .containsEntry("reason", "NO_MATCHED_DEPOSIT_PAST_THRESHOLD");
        });
  }

  @Test
  void aBreakOpenPastTheThresholdIsAHighSeverityReviewItem() throws SQLException {
    reconcileOneStatement();
    UUID open =
        UUID.fromString(
            text(
                "SELECT id::text FROM ledger.reconciliation_breaks WHERE ledger_id = ?"
                    + " AND kind = 'UNEXPECTED_CREDIT'",
                setup.ledgerId()));
    assertThat(verify().warnings())
        .extracting(w -> w.check())
        .doesNotContain(ReviewSeverity.RECONCILIATION_BREAK_OVERDUE);
    tamper(
        List.of("reconciliation_breaks reconciliation_breaks_guarded"),
        "UPDATE ledger.reconciliation_breaks SET opened_at = now() - interval '8 days'"
            + " WHERE id = '"
            + open
            + "'");

    assertThat(verify().warnings())
        .filteredOn(w -> w.check().equals(ReviewSeverity.RECONCILIATION_BREAK_OVERDUE))
        .singleElement()
        .satisfies(w -> {
          assertThat(w.severity()).isEqualTo(ReviewSeverity.HIGH);
          assertThat(w.detail())
              .containsEntry("breakId", open.toString())
              .containsEntry("kind", "UNEXPECTED_CREDIT")
              .containsEntry("reason", "OPEN_PAST_THRESHOLD");
        });
  }

  @Test
  void aPaidPayoutWithoutItsBankDebitPastTheThresholdIsAHighSeverityReviewItem()
      throws SQLException {
    setup = setUp(RV_A, SIM_A, "USD", 0, "0");
    dailySettings(setup.merchantId(), 2, "1.00", "USD");
    capture = captureTransaction(capturedCard(setup, "30.00", "USD"));
    settle(RV_A, setup.ledgerId(), "USD", List.of(capture));
    launchAssembly(setup.ledgerId(), "USD", lastBusinessDay());
    launchFile(setup.ledgerId(), "USD", lastBusinessDay());
    String payout = payoutId(payouts(setup.ledgerId(), "?status=SUBMITTED").get(0)).toString();
    Response paid = post("/v1/payouts/" + payout + "/paid", admin, null);
    assertThat(paid.status()).as(paid.text()).isEqualTo(200);
    assertThat(verify().warnings())
        .extracting(w -> w.check())
        .doesNotContain(ReviewSeverity.PAYOUT_DEBIT_NOT_RECONCILED);
    tamper(
        List.of("payouts payouts_guard", "payouts payouts_consistent"),
        "UPDATE ledger.payouts SET paid_at = now() - interval '4 days' WHERE id = '"
            + payout
            + "'");

    assertThat(verify().warnings())
        .filteredOn(w -> w.check().equals(ReviewSeverity.PAYOUT_DEBIT_NOT_RECONCILED))
        .singleElement()
        .satisfies(w -> {
          assertThat(w.severity()).isEqualTo(ReviewSeverity.HIGH);
          assertThat(w.detail())
              .containsEntry("payoutId", payout)
              .containsEntry("reason", "NO_MATCHED_DEBIT_PAST_THRESHOLD");
        });
  }
}
