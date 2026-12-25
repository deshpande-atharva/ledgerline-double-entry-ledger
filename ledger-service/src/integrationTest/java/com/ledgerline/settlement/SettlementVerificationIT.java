package com.ledgerline.settlement;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.verification.VerificationRun;
import java.sql.Connection;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.List;
import java.util.UUID;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;

/**
 * The verifier's settlement checks find tampering that the database would have refused: each test
 * changes settled data as the schema owner with the enforcing triggers disabled for that change
 * only, then runs the verifier.
 */
class SettlementVerificationIT extends SettlementTestSupport {

  private static final String STL_V = "STL-V";

  private Setup setup;
  private UUID batchId;

  @BeforeEach
  void settleOnePayment() {
    setup = setUp(STL_V, SIM_A, "USD", 200, "0.05");
    UUID payment = capturedCard(setup, "30.00", "USD");
    assertThat(
            launch(
                    STL_V,
                    setup.ledgerId(),
                    USD,
                    settlementDateOf(List.of(captureTransaction(payment))))
                .status())
        .isEqualTo("COMPLETED");
    batchId = UUID.fromString(onlyBatch(setup.ledgerId()).path("id").asString());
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
  void aSourceSettledTwiceIsReported() throws SQLException {
    String copy =
        "INSERT INTO ledger.settlement_items (id, batch_id, payment_id, refund_id,"
            + " source_transaction_id, kind, gross_minor, processor_fee_minor, net_minor,"
            + " captured_or_refunded_at, late)"
            + " SELECT gen_random_uuid(), batch_id, payment_id, refund_id, source_transaction_id,"
            + " kind, gross_minor, processor_fee_minor, net_minor, captured_or_refunded_at, true"
            + " FROM ledger.settlement_items WHERE batch_id = '"
            + batchId
            + "'";
    tamper(
        List.of("settlement_items settlement_items_guard"),
        "ALTER TABLE ledger.settlement_items DROP CONSTRAINT settlement_items_source_key",
        copy);
    try {
      assertReported("INV-35", "one_settlement_per_source", "SOURCE_SETTLED_2_TIMES");
    } finally {
      tamper(
          List.of("settlement_items settlement_items_guard"),
          "DELETE FROM ledger.settlement_items WHERE batch_id = '" + batchId + "' AND late",
          "ALTER TABLE ledger.settlement_items ADD CONSTRAINT settlement_items_source_key"
              + " UNIQUE (source_transaction_id)");
    }
    assertVerifiesClean(setup.ledgerId());
  }

  @Test
  void batchTotalsThatDifferFromTheItemsAreReported() throws SQLException {
    tamper(
        List.of(
            "settlement_batches settlement_batches_guard",
            "settlement_batches settlement_batches_consistent"),
        "UPDATE ledger.settlement_batches SET item_count = item_count + 1 WHERE id = '"
            + batchId
            + "'");

    assertReported("INV-36", "settlement_batch_totals_match_items", "TOTALS_DIFFER_FROM_ITEMS");
  }

  @Test
  void aPostingThatDiffersFromTheBatchIsReported() throws SQLException {
    tamper(
        List.of(
            "settlement_items settlement_items_guard",
            "settlement_batches settlement_batches_guard",
            "settlement_batches settlement_batches_consistent"),
        "UPDATE ledger.settlement_items SET processor_fee_minor = processor_fee_minor + 1,"
            + " net_minor = net_minor - 1 WHERE batch_id = '"
            + batchId
            + "'",
        "UPDATE ledger.settlement_batches SET fee_minor = fee_minor + 1, net_minor = net_minor - 1"
            + " WHERE id = '"
            + batchId
            + "'");

    VerificationRun run = verify();
    assertThat(run.violations())
        .extracting(v -> v.invariant())
        .contains("INV-37")
        .doesNotContain("INV-36", "INV-38");
    assertReported("INV-37", "settlement_posting_matches_batch", "POSTING_DIFFERS_FROM_TOTALS");
  }

  @Test
  void aReceivableThatDiffersFromCapturesRefundsAndSettlementsIsReported() throws SQLException {
    tamper(
        List.of(
            "settlement_items settlement_items_guard",
            "settlement_batches settlement_batches_guard",
            "settlement_batches settlement_batches_consistent"),
        "UPDATE ledger.settlement_items SET gross_minor = gross_minor + 1, net_minor = net_minor + 1"
            + " WHERE batch_id = '"
            + batchId
            + "'",
        "UPDATE ledger.settlement_batches SET gross_minor = gross_minor + 1,"
            + " net_minor = net_minor + 1 WHERE id = '"
            + batchId
            + "'");

    assertReported("INV-38", "processor_receivable_equation", "RECEIVABLE_DIFFERS");
  }
}
