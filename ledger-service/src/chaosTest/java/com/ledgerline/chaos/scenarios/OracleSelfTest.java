package com.ledgerline.chaos.scenarios;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.chaos.oracle.CorrectnessOracle;
import com.ledgerline.chaos.oracle.OracleReport;
import com.ledgerline.chaos.workload.Workload;
import java.time.Duration;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.util.List;
import org.junit.jupiter.api.Test;

/**
 * Proves the oracle can fail: after a clean run, the database is corrupted in one way per check
 * (with triggers bypassed, as only a superuser can): balance drift, an altered entry, a duplicated
 * payment, a captured amount the processor disagrees with, an outbox event that never reached
 * Kafka, a published outbox row deleted after it was consumed, a delivery the receiver never saw
 * and a job left running. Every corresponding check must fail. The topology is discarded
 * afterwards.
 */
class OracleSelfTest extends ChaosScenario {

  @Test
  void everyKindOfCorruptionIsDetected() {
    Workload w = workload(901);
    w.run(80, 6);
    w.drain(Duration.ofMinutes(2));
    w.payoutJob("ASSEMBLY", LocalDate.now(ZoneOffset.UTC)).require(200, 201);
    OracleReport clean = verify("oracle-self-test-clean", List.of(w));
    assertThat(clean.failures()).as(clean.text()).isEmpty();
    env.markDirty();
    String ledger = w.fixture().ledgerId();
    String suspense = w.fixture().accounts().get("SUSPENSE");
    db.execute(
        "SET session_replication_role = replica",
        "UPDATE ledger.account_balances SET posted_credits = posted_credits + 1 WHERE account_id = '"
            + suspense
            + "'",
        "UPDATE ledger.entries SET amount_minor = amount_minor + 1 WHERE ctid = (SELECT ctid FROM ledger.entries"
            + " WHERE account_id <> '"
            + suspense
            + "' AND status = 'POSTED' LIMIT 1)",
        "CREATE TEMP TABLE dup_payment AS SELECT * FROM ledger.payment_intents WHERE ledger_id = '"
            + ledger
            + "' AND method = 'CARD' AND capture_transaction_id IS NULL"
            + " AND fee_transaction_id IS NULL AND hold_id IS NULL LIMIT 1",
        "UPDATE dup_payment SET id = gen_random_uuid()",
        "INSERT INTO ledger.payment_intents OVERRIDING SYSTEM VALUE SELECT * FROM dup_payment",
        "UPDATE ledger.payment_intents SET captured_amount_minor = captured_amount_minor - 1 WHERE id = (SELECT id FROM"
            + " ledger.payment_intents WHERE ledger_id = '"
            + ledger
            + "' AND method = 'CARD' AND status = 'CAPTURED' LIMIT 1)",
        "CREATE TEMP TABLE ghost_event AS SELECT * FROM ledger.outbox_events LIMIT 1",
        "UPDATE ghost_event SET id = gen_random_uuid(), seq = (SELECT max(seq) + 1 FROM ledger.outbox_events),"
            + " source_id = gen_random_uuid(), aggregate_version = aggregate_version + 100000",
        "UPDATE ghost_event SET payload_json = jsonb_set(jsonb_set(payload_json,"
            + " '{envelope,event_id}', to_jsonb(id::text)), '{envelope,aggregate_version}',"
            + " to_jsonb(aggregate_version))",
        "INSERT INTO ledger.outbox_events OVERRIDING SYSTEM VALUE SELECT * FROM ghost_event",
        "CREATE TEMP TABLE ghost_delivery AS SELECT * FROM ledger.webhook_deliveries WHERE status = 'SUCCEEDED' LIMIT 1",
        "UPDATE ghost_delivery SET id = gen_random_uuid(), event_id = gen_random_uuid()",
        "INSERT INTO ledger.webhook_deliveries OVERRIDING SYSTEM VALUE SELECT * FROM ghost_delivery",
        "DELETE FROM ledger.outbox_events WHERE id = (SELECT o.id FROM ledger.outbox_events o"
            + " WHERE o.published_at IS NOT NULL AND EXISTS (SELECT 1 FROM ledger.consumed_events c"
            + " WHERE c.event_id = o.id) ORDER BY o.seq LIMIT 1)",
        "UPDATE batch.batch_job_execution SET status = 'STARTED', end_time = NULL WHERE job_execution_id ="
            + " (SELECT max(job_execution_id) FROM batch.batch_job_execution)");
    OracleReport corrupted =
        new CorruptionOracle(oracle).verify("oracle-self-test-corrupted", List.of(w));
    corrupted.write(env.reportDirectory());
    assertThat(corrupted.failures())
        .extracting(OracleReport.Check::name)
        .contains(
            "quiesced",
            "verifier: zero violations",
            "balance rebuild VERIFY: zero drift",
            "trial balance zero per currency",
            "no duplicate ledger effect",
            "processors agree with the ledger",
            "outbox: every event published and in Kafka",
            "consumers applied each event once",
            "webhooks: one delivery per endpoint and event, every success received",
            "no batch job left running");
  }

  /** The oracle with a short quiesce timeout, since the corrupted batch job never finishes. */
  private record CorruptionOracle(CorrectnessOracle oracle) {
    OracleReport verify(String scenario, List<Workload> workloads) {
      return oracle.verify(scenario, workloads, Duration.ofSeconds(20));
    }
  }
}
