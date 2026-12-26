package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;

import io.ledgerline.simulator.SettlementReportGenerator;
import io.ledgerline.simulator.SettlementTermsConfig;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.function.UnaryOperator;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;

class SettlementReportReconciliationIT extends ReconciliationTestSupport {

  private static final String SR_A = "SR-A";
  private static final SettlementTermsConfig TERMS = simulatorTerms("USD", 250, 10);

  private String report(List<UUID> payments, LocalDate date) {
    return new SettlementReportGenerator()
        .generate(
            operationsOf(SIM_A, payments), TERMS, date, "SIM-USD-" + DAY.format(date), 1, Map.of())
        .csv();
  }

  /** Rewrites a report's detail rows and recomputes its trailer. */
  private static String rewrite(String csv, UnaryOperator<List<String[]>> change) {
    List<String> lines = csv.lines().toList();
    List<String[]> rows = new ArrayList<>();
    for (String line : lines.subList(2, lines.size() - 1)) {
      rows.add(line.split(",", -1));
    }
    List<String[]> changed = change.apply(rows);
    StringBuilder out = new StringBuilder();
    out.append(lines.get(0)).append('\n').append(lines.get(1)).append('\n');
    long gross = 0;
    long fee = 0;
    for (String[] r : changed) {
      r[9] = Long.toString(Long.parseLong(r[7]) - Long.parseLong(r[8]));
      out.append(String.join(",", r)).append('\n');
      gross += Long.parseLong(r[7]);
      fee += Long.parseLong(r[8]);
    }
    out.append("T,")
        .append(changed.size())
        .append(',')
        .append(gross)
        .append(',')
        .append(fee)
        .append(',')
        .append(gross - fee)
        .append('\n');
    return out.toString();
  }

  private static String[] rowOf(List<String[]> rows, UUID payment) {
    return rows.stream()
        .filter(r -> r[4].startsWith("pay_" + payment + "_capture"))
        .findFirst()
        .orElseThrow();
  }

  private static long transactionCount(UUID ledgerId) {
    return count("SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = ?", ledgerId);
  }

  private List<UUID> captures(Setup s, String... amounts) {
    List<UUID> payments = new ArrayList<>();
    for (String amount : amounts) {
      payments.add(capturedCard(s, amount, "USD"));
    }
    return payments;
  }

  private static List<UUID> captureTxns(List<UUID> payments) {
    return payments.stream().map(SettlementReportReconciliationIT::captureTransaction).toList();
  }

  @Test
  void aCleanReportMatchesEveryItemAndPostsNothing() {
    Setup s = setUp(SR_A, SIM_A, "USD", 250, "0.10");
    List<UUID> payments = captures(s, "100.00", "50.00", "20.01");
    UUID refund = refunded(payments.get(0), "30.00", "USD");
    List<UUID> txns = new ArrayList<>(captureTxns(payments));
    txns.add(refundTransaction(refund));
    settle(SR_A, s.ledgerId(), "USD", txns);
    LocalDate date = settlementDateOf(txns);
    long before = transactionCount(s.ledgerId());

    JsonNode file = uploaded(s.ledgerId(), "SETTLEMENT_REPORT", SR_A, report(payments, date));

    assertThat(file.path("status").asString()).isEqualTo("RECONCILED");
    assertThat(file.path("businessDate").asString()).isEqualTo(date.toString());
    assertThat(file.path("lineCount").asInt()).isEqualTo(4);
    assertThat(classifications("settlement_report_lines", fileId(file)))
        .containsOnly("MATCHED")
        .hasSize(4);
    assertThat(breaks(s.ledgerId(), "")).isEmpty();
    assertThat(transactionCount(s.ledgerId())).isEqualTo(before);
    assertThat(
            count(
                "SELECT count(*) FROM ledger.reconciliation_expectations WHERE ledger_id = ?",
                s.ledgerId()))
        .isZero();
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void eachKindOfDiscrepancyIsClassifiedAndAMissingItemBreaksAfterTheGraceDay() {
    Setup s = setUp(SR_A, SIM_A, "USD", 250, "0.10");
    List<UUID> p = captures(s, "10.00", "11.00", "12.00", "13.00", "14.00", "15.00");
    settle(SR_A, s.ledgerId(), "USD", captureTxns(p));
    LocalDate date = settlementDateOf(captureTxns(p));
    String csv =
        rewrite(
            report(p, date),
            rows -> {
              List<String[]> out = new ArrayList<>(rows);
              out.add(rowOf(rows, p.get(0)).clone());
              rowOf(out, p.get(1))[7] = "1199";
              rowOf(out, p.get(2))[8] = "1";
              rowOf(out, p.get(3))[10] = "EUR";
              out.remove(rowOf(out, p.get(4)));
              String[] extra = rowOf(rows, p.get(5)).clone();
              extra[3] = "unk_1";
              extra[4] = "pay_" + UUID.randomUUID() + "_capture_1";
              out.add(extra);
              return out;
            });

    JsonNode file = uploaded(s.ledgerId(), "SETTLEMENT_REPORT", SR_A, csv);

    assertThat(file.path("status").asString()).isEqualTo("RECONCILED");
    assertThat(classifications("settlement_report_lines", fileId(file)))
        .containsExactlyInAnyOrder(
            "MATCHED",
            "MATCHED",
            "DUPLICATE_IN_REPORT",
            "AMOUNT_MISMATCH",
            "FEE_MISMATCH",
            "CURRENCY_MISMATCH",
            "UNEXPECTED_IN_REPORT");
    assertThat(openBreakKinds(s.ledgerId()))
        .containsExactly(
            "AMOUNT_MISMATCH",
            "CURRENCY_MISMATCH",
            "DUPLICATE_IN_REPORT",
            "FEE_MISMATCH",
            "UNEXPECTED_IN_REPORT");
    assertThat(
            text(
                "SELECT status FROM ledger.reconciliation_expectations WHERE subject_id ="
                    + " (SELECT id FROM ledger.settlement_items WHERE source_transaction_id = ?)",
                captureTransaction(p.get(4))))
        .isEqualTo("PENDING");
    JsonNode fee = stream(breaks(s.ledgerId(), "?kind=FEE_MISMATCH")).findFirst().orElseThrow();
    assertThat(fee.path("expectedMinor").asLong()).isEqualTo(40);
    assertThat(fee.path("actualMinor").asLong()).isEqualTo(1);
    assertThat(fee.path("subjectType").asString()).isEqualTo("SETTLEMENT_ITEM");

    LocalDate next = UTC_CALENDAR.nextBusinessDay(date);
    assertThat(launch(SR_A, s.ledgerId(), USD, next).status()).isEqualTo("COMPLETED");
    JsonNode nextFile = uploaded(s.ledgerId(), "SETTLEMENT_REPORT", SR_A, report(p, next));
    assertThat(nextFile.path("status").asString()).isEqualTo("RECONCILED");
    assertThat(openBreakKinds(s.ledgerId())).contains("MISSING_IN_REPORT");
    JsonNode missing =
        stream(breaks(s.ledgerId(), "?kind=MISSING_IN_REPORT")).findFirst().orElseThrow();
    assertThat(missing.path("expectedMinor").asLong()).isEqualTo(1400);
    assertThat(
            count(
                "SELECT count(*) FROM ledger.outbox_events WHERE ledger_id = ?"
                    + " AND event_type = 'ReconciliationBreakOpened'",
                s.ledgerId()))
        .isEqualTo(6);
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void anItemTheProcessorReportsADayLateIsATimingBreakResolvedAutomatically() {
    Setup s = setUp(SR_A, SIM_A, "USD", 0, "0");
    List<UUID> p = captures(s, "21.00", "22.00");
    settle(SR_A, s.ledgerId(), "USD", captureTxns(p));
    LocalDate date = settlementDateOf(captureTxns(p));
    LocalDate next = UTC_CALENDAR.nextBusinessDay(date);
    SettlementTermsConfig free = simulatorTerms("USD", 0, 0);
    String full =
        new SettlementReportGenerator()
            .generate(operationsOf(SIM_A, p), free, date, "SIM-X", 1, Map.of())
            .csv();
    String[] shifted = new String[1];
    String own =
        rewrite(
            full,
            rows -> {
              List<String[]> out = new ArrayList<>(rows);
              String[] row = rowOf(rows, p.get(1));
              shifted[0] = String.join(",", row);
              out.remove(row);
              return out;
            });
    JsonNode first = uploaded(s.ledgerId(), "SETTLEMENT_REPORT", SR_A, own);
    assertThat(first.path("status").asString()).isEqualTo("RECONCILED");
    assertThat(breaks(s.ledgerId(), "")).isEmpty();

    assertThat(launch(SR_A, s.ledgerId(), USD, next).status()).isEqualTo("COMPLETED");
    String late =
        "H,1,%s,USD,SIM-Y\n".formatted(next)
            + full.lines().skip(1).findFirst().orElseThrow()
            + "\n"
            + shifted[0].replace("," + date + ",", "," + next + ",").replace("SIM-X", "SIM-Y")
            + "\nT,1,2200,0,2200\n";
    JsonNode second = uploaded(s.ledgerId(), "SETTLEMENT_REPORT", SR_A, late);

    assertThat(second.path("status").asString()).as(second.toString()).isEqualTo("RECONCILED");
    assertThat(classifications("settlement_report_lines", fileId(second)))
        .containsExactly("TIMING");
    JsonNode timing = breaks(s.ledgerId(), "").get(0);
    assertThat(timing.path("kind").asString()).isEqualTo("TIMING");
    assertThat(timing.path("status").asString()).isEqualTo("RESOLVED");
    assertThat(timing.path("resolution").asString()).isEqualTo("AUTO_TIMING");
    assertThat(breaks(s.ledgerId(), "?open=true")).isEmpty();
    assertThat(
            count(
                "SELECT count(*) FROM ledger.outbox_events WHERE ledger_id = ?"
                    + " AND event_type = 'ReconciliationBreakResolved'",
                s.ledgerId()))
        .isEqualTo(1);
    assertVerifiesClean(s.ledgerId());
  }

  @Test
  void anItemLedgerlineSettledLateInTheNextBatchIsATimingBreakUntilItsOwnReport() {
    Setup s = setUp(SR_A, SIM_A, "USD", 0, "0");
    UUID a = capturedCard(s, "31.00", "USD");
    settle(SR_A, s.ledgerId(), "USD", List.of(captureTransaction(a)));
    LocalDate date = settlementDateOf(List.of(captureTransaction(a)));
    UUID b = capturedCard(s, "32.00", "USD");
    settle(SR_A, s.ledgerId(), "USD", List.of(captureTransaction(b)));
    LocalDate next = UTC_CALENDAR.nextBusinessDay(date);
    assertThat(
            text(
                "SELECT b.settlement_date::text FROM ledger.settlement_items i"
                    + " JOIN ledger.settlement_batches b ON b.id = i.batch_id"
                    + " WHERE i.source_transaction_id = ?",
                captureTransaction(b)))
        .isEqualTo(next.toString());

    SettlementTermsConfig free = simulatorTerms("USD", 0, 0);
    String processorsDay =
        new SettlementReportGenerator()
            .generate(operationsOf(SIM_A, List.of(a, b)), free, date, "SIM-Z", 1, Map.of())
            .csv();
    JsonNode first = uploaded(s.ledgerId(), "SETTLEMENT_REPORT", SR_A, processorsDay);
    assertThat(classifications("settlement_report_lines", fileId(first)))
        .containsExactlyInAnyOrder("MATCHED", "TIMING");
    assertThat(openBreakKinds(s.ledgerId())).containsExactly("TIMING");

    String empty =
        "H,1,%s,USD,SIM-W\n".formatted(next)
            + processorsDay.lines().skip(1).findFirst().orElseThrow()
            + "\nT,0,0,0,0\n";
    uploaded(s.ledgerId(), "SETTLEMENT_REPORT", SR_A, empty);

    assertThat(breaks(s.ledgerId(), "?open=true")).isEmpty();
    assertThat(breaks(s.ledgerId(), "").get(0).path("resolution").asString())
        .isEqualTo("AUTO_TIMING");
    assertThat(
            count(
                "SELECT count(*) FROM ledger.reconciliation_expectations WHERE ledger_id = ?"
                    + " AND status = 'PENDING'",
                s.ledgerId()))
        .isZero();
  }

  @Test
  void aReportOfADateWithoutABatchFindsNoItemsAndAReconciledFileIsNotRunAgain() {
    Setup s = setUp(SR_A, SIM_A, "USD", 0, "0");
    UUID a = capturedCard(s, "41.00", "USD");
    LocalDate date = settlementDateOf(List.of(captureTransaction(a)));
    SettlementTermsConfig free = simulatorTerms("USD", 0, 0);
    String csv =
        new SettlementReportGenerator()
            .generate(operationsOf(SIM_A, List.of(a)), free, date, "SIM-R", 1, Map.of())
            .csv();

    JsonNode early = uploaded(s.ledgerId(), "SETTLEMENT_REPORT", SR_A, csv);

    assertThat(early.path("status").asString()).isEqualTo("RECONCILED");
    assertThat(classifications("settlement_report_lines", fileId(early)))
        .containsExactly("UNEXPECTED_IN_REPORT");
    long executions =
        count(
            "SELECT count(*) FROM batch.batch_job_execution_params WHERE parameter_value = ?",
            fileId(early).toString());
    Response retried =
        post(
            "/v1/ledgers/" + s.ledgerId() + "/inbound-files/" + fileId(early) + "/reconcile",
            admin,
            null);
    assertThat(retried.status()).as(retried.text()).isEqualTo(200);
    assertThat(retried.json().path("status").asString()).isEqualTo("RECONCILED");
    assertThat(
            count(
                "SELECT count(*) FROM batch.batch_job_execution_params WHERE parameter_value = ?",
                fileId(early).toString()))
        .isEqualTo(executions);
    assertThat(breaks(s.ledgerId(), "")).hasSize(1);
  }
}
