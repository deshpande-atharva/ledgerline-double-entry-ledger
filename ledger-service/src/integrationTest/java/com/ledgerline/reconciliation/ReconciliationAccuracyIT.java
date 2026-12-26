package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;

import io.ledgerline.simulator.BankDiscrepancy;
import io.ledgerline.simulator.BankStatementGenerator;
import io.ledgerline.simulator.BankStatementGenerator.PaidPayout;
import io.ledgerline.simulator.Discrepancy;
import io.ledgerline.simulator.PayoutBank;
import io.ledgerline.simulator.PayoutOutcome;
import io.ledgerline.simulator.SettlementReportGenerator;
import io.ledgerline.simulator.SettlementTermsConfig;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.Set;
import java.util.TreeMap;
import java.util.TreeSet;
import java.util.UUID;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.ValueSource;
import org.springframework.http.HttpMethod;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

/**
 * Measures how Ledgerline classifies the simulators' files against their ground-truth labels: for
 * each seed, a settlement report pair, a payout status file and bank statement pairs are generated
 * with planted discrepancies, ingested through the API, and every subject's resulting
 * classification is compared with the label the simulator wrote for it. A subject is an applied
 * capture or a row the simulator invented (settlement reports), an instructed payout or an invented
 * line (status files), and a processor deposit or a paid payout (bank statements). The confusion
 * matrices are written to {@code build/reports/reconciliation-accuracy.md}.
 */
class ReconciliationAccuracyIT extends ReconciliationTestSupport {

  private static final String NONE = "NONE";
  private static final JsonMapper JSON = JsonMapper.builder().build();
  private static final Map<String, Matrix> MATRICES = new LinkedHashMap<>();

  private static final Map<Discrepancy, Double> REPORT_RATES = new HashMap<>();
  private static final Map<PayoutOutcome, Double> STATUS_RATES = new HashMap<>();
  private static final Map<BankDiscrepancy, Double> BANK_RATES = new HashMap<>();

  static {
    for (Discrepancy d : Discrepancy.values()) {
      REPORT_RATES.put(d, 0.05);
    }
    STATUS_RATES.put(PayoutOutcome.RETURNED_ACCOUNT_CLOSED, 0.08);
    STATUS_RATES.put(PayoutOutcome.RETURNED_INVALID_DESTINATION, 0.08);
    STATUS_RATES.put(PayoutOutcome.AMOUNT_ALTERED, 0.10);
    STATUS_RATES.put(PayoutOutcome.MISSING, 0.10);
    STATUS_RATES.put(PayoutOutcome.UNKNOWN_EXTRA, 0.10);
    STATUS_RATES.put(PayoutOutcome.DUPLICATE_LINE, 0.10);
    BANK_RATES.put(BankDiscrepancy.MISSING_DEPOSIT, 0.12);
    BANK_RATES.put(BankDiscrepancy.DEPOSIT_AMOUNT_MISMATCH, 0.12);
    BANK_RATES.put(BankDiscrepancy.SPLIT_DEPOSIT, 0.12);
    BANK_RATES.put(BankDiscrepancy.LATE_DEPOSIT, 0.12);
    BANK_RATES.put(BankDiscrepancy.UNKNOWN_CREDIT, 0.12);
    BANK_RATES.put(BankDiscrepancy.MISSING_PAYOUT_DEBIT, 0.12);
    BANK_RATES.put(BankDiscrepancy.PAYOUT_DEBIT_AMOUNT_MISMATCH, 0.12);
    BANK_RATES.put(BankDiscrepancy.UNEXPLAINED_FEE, 0.12);
    BANK_RATES.put(BankDiscrepancy.DUPLICATE_LINE, 0.08);
  }

  /** Truth (rows) against prediction (columns) for one file kind and seed. */
  static final class Matrix {

    private final Map<String, Map<String, Integer>> cells = new TreeMap<>();

    void add(String truth, String predicted) {
      cells.computeIfAbsent(truth, t -> new TreeMap<>()).merge(predicted, 1, Integer::sum);
    }

    int total() {
      return cells.values().stream()
          .flatMap(m -> m.values().stream())
          .mapToInt(Integer::intValue)
          .sum();
    }

    int correct() {
      return cells.entrySet().stream()
          .mapToInt(e -> e.getValue().getOrDefault(e.getKey(), 0))
          .sum();
    }

    int planted() {
      return cells.entrySet().stream()
          .filter(e -> !e.getKey().equals(NONE))
          .flatMap(e -> e.getValue().values().stream())
          .mapToInt(Integer::intValue)
          .sum();
    }

    /** Labeled discrepancies that produced no finding, and clean subjects that produced one. */
    int detectionErrors() {
      int missed = 0;
      int raised = 0;
      for (Map.Entry<String, Map<String, Integer>> row : cells.entrySet()) {
        for (Map.Entry<String, Integer> cell : row.getValue().entrySet()) {
          boolean truthClean = row.getKey().equals(NONE);
          boolean predictedClean = cell.getKey().equals(NONE);
          if (!truthClean && predictedClean) {
            missed += cell.getValue();
          }
          if (truthClean && !predictedClean) {
            raised += cell.getValue();
          }
        }
      }
      return missed + raised;
    }

    String render(String title) {
      Set<String> labels = new TreeSet<>(cells.keySet());
      cells.values().forEach(m -> labels.addAll(m.keySet()));
      StringBuilder s = new StringBuilder("### ").append(title).append("\n\n");
      s.append("| truth \\ predicted |");
      labels.forEach(l -> s.append(' ').append(l).append(" |"));
      s.append("\n|---|");
      labels.forEach(l -> s.append("---|"));
      s.append('\n');
      for (String truth : labels) {
        if (!cells.containsKey(truth)) {
          continue;
        }
        s.append("| ").append(truth).append(" |");
        for (String predicted : labels) {
          int n = cells.get(truth).getOrDefault(predicted, 0);
          s.append(' ').append(n == 0 ? "" : Integer.toString(n)).append(" |");
        }
        s.append('\n');
      }
      s.append("\n| class | support | precision | recall |\n|---|---|---|---|\n");
      for (String label : labels) {
        int support = cells.getOrDefault(label, Map.of()).values().stream().mapToInt(i -> i).sum();
        int predicted = cells.values().stream().mapToInt(m -> m.getOrDefault(label, 0)).sum();
        int hits = cells.getOrDefault(label, Map.of()).getOrDefault(label, 0);
        s.append("| ")
            .append(label)
            .append(" | ")
            .append(support)
            .append(" | ")
            .append(ratio(hits, predicted))
            .append(" | ")
            .append(ratio(hits, support))
            .append(" |\n");
      }
      s.append("\nSubjects: ")
          .append(total())
          .append("; planted discrepancies: ")
          .append(planted())
          .append("; exact classifications: ")
          .append(correct())
          .append('/')
          .append(total())
          .append("; detection errors (missed discrepancies or findings on clean subjects): ")
          .append(detectionErrors())
          .append(".\n\n");
      return s.toString();
    }

    private static String ratio(int numerator, int denominator) {
      return denominator == 0 ? "n/a" : "%.3f".formatted((double) numerator / denominator);
    }
  }

  private static List<JsonNode> labels(String jsonLines) {
    return jsonLines.lines().filter(l -> !l.isBlank()).map(JSON::readTree).toList();
  }

  private static List<String> amounts(long seed, int n) {
    Random random = new Random(seed);
    List<String> out = new ArrayList<>();
    for (int i = 0; i < n; i++) {
      out.add("%d.%02d".formatted(5 + random.nextInt(400), random.nextInt(100)));
    }
    return out;
  }

  private static synchronized void record(String title, Matrix matrix) {
    MATRICES.put(title, matrix);
  }

  @AfterAll
  static void writeReport() throws IOException {
    StringBuilder s = new StringBuilder("## Reconciliation accuracy against simulator labels\n\n");
    MATRICES.forEach((title, m) -> s.append(m.render(title)));
    Path report = Path.of("build", "reports", "reconciliation-accuracy.md");
    Files.createDirectories(report.getParent());
    Files.writeString(report, s.toString(), StandardCharsets.UTF_8);
    System.out.println(s);
  }

  @ParameterizedTest(name = "seed {0}")
  @ValueSource(longs = {11, 23, 47})
  void settlementReports(long seed) {
    String integration = "AC-S" + seed;
    SettlementTermsConfig terms = simulatorTerms("USD", 250, 10);
    Setup s = setUp(integration, SIM_A, "USD", 250, "0.10");
    List<UUID> payments = new ArrayList<>();
    for (String amount : amounts(seed, 30)) {
      payments.add(capturedCard(s, amount, "USD"));
    }
    Map<UUID, UUID> transactionOf = new HashMap<>();
    payments.forEach(p -> transactionOf.put(p, captureTransaction(p)));
    settle(integration, s.ledgerId(), "USD", List.copyOf(transactionOf.values()));
    LocalDate date = settlementDateOf(List.copyOf(transactionOf.values()));
    LocalDate next = UTC_CALENDAR.nextBusinessDay(date);
    assertThat(launch(integration, s.ledgerId(), USD, next).status()).isEqualTo("COMPLETED");

    var operations = operationsOf(SIM_A, payments);
    List<JsonNode> labels = new ArrayList<>();
    for (LocalDate day : List.of(date, next)) {
      SettlementReportGenerator.Report report =
          new SettlementReportGenerator()
              .generate(
                  operations, terms, day, integration + "-" + DAY.format(day), seed, REPORT_RATES);
      JsonNode file = uploaded(s.ledgerId(), "SETTLEMENT_REPORT", integration, report.csv());
      assertThat(file.path("status").asString()).as(file.toString()).isEqualTo("RECONCILED");
      labels.addAll(labels(report.labels()));
    }

    Map<String, String> truth = new LinkedHashMap<>();
    operations.forEach(op -> truth.put(op.merchantReference(), NONE));
    for (JsonNode label : labels) {
      String discrepancy = label.path("discrepancy").asString();
      if (discrepancy.equals(Discrepancy.UNKNOWN_EXTRA.name())) {
        truth.put(label.path("extra").path("merchant_reference").asString(), discrepancy);
      } else {
        truth.put(label.path("merchant_reference").asString(), discrepancy);
      }
    }
    Map<String, Set<String>> classes = new HashMap<>();
    for (String row :
        rows(
            "SELECT l.merchant_reference, l.classification FROM ledger.settlement_report_lines l"
                + " JOIN ledger.inbound_files f ON f.id = l.file_id WHERE f.ledger_id = ?",
            s.ledgerId())) {
      String[] f = row.split("\\|");
      classes.computeIfAbsent(f[0], k -> new HashSet<>()).add(f[1]);
    }
    Set<String> missing =
        new HashSet<>(
            rows(
                "SELECT i.source_transaction_id::text FROM ledger.reconciliation_breaks b"
                    + " JOIN ledger.settlement_items i ON i.id = b.subject_id"
                    + " WHERE b.ledger_id = ? AND b.kind = 'MISSING_IN_REPORT'",
                s.ledgerId()));
    Map<String, UUID> transactionByReference = new HashMap<>();
    payments.forEach(p ->
        operations.stream()
            .filter(op -> op.merchantReference().startsWith("pay_" + p + "_"))
            .forEach(
                op -> transactionByReference.put(op.merchantReference(), transactionOf.get(p))));

    Matrix matrix = new Matrix();
    truth.forEach((reference, label) -> {
      UUID txn = transactionByReference.get(reference);
      Set<String> c = classes.getOrDefault(reference, Set.of());
      String predicted;
      if (txn != null && missing.contains(txn.toString())) {
        predicted = Discrepancy.MISSING.name();
      } else if (c.contains("DUPLICATE_IN_REPORT")) {
        predicted = Discrepancy.DUPLICATED.name();
      } else if (c.contains("AMOUNT_MISMATCH")) {
        predicted = Discrepancy.AMOUNT_MISMATCH.name();
      } else if (c.contains("FEE_MISMATCH")) {
        predicted = Discrepancy.FEE_MISMATCH.name();
      } else if (c.contains("CURRENCY_MISMATCH")) {
        predicted = Discrepancy.CURRENCY_MISMATCH.name();
      } else if (c.contains("TIMING")) {
        predicted = Discrepancy.TIMING_SHIFT.name();
      } else if (c.contains("UNEXPECTED_IN_REPORT")) {
        predicted = Discrepancy.UNKNOWN_EXTRA.name();
      } else if (c.equals(Set.of("MATCHED"))) {
        predicted = NONE;
      } else {
        predicted = "UNRESOLVED";
      }
      matrix.add(label, predicted);
    });
    record("Settlement reports, seed " + seed, matrix);
    assertThat(matrix.planted()).isPositive();
    assertThat(matrix.correct()).as(matrix.render("seed " + seed)).isEqualTo(matrix.total());
    assertVerifiesClean(s.ledgerId());
  }

  private record Ledger(Setup setup, String integration, List<UUID> payments) {}

  private Ledger depositLedger(String integration, int merchants, List<String> amounts) {
    Setup s = setUp(integration, SIM_A, "USD", 0, "0");
    List<UUID> payments = new ArrayList<>();
    for (int i = 0; i < merchants; i++) {
      UUID m = i == 0 ? s.merchantId() : merchant(s.ledgerId(), "M" + (i + 1), "USD");
      dailySettings(m, 2, "1.00", "USD");
      payments.add(capturedCard(m, amounts.get(i), "USD"));
    }
    settle(
        integration,
        s.ledgerId(),
        "USD",
        payments.stream().map(ReconciliationAccuracyIT::captureTransaction).toList());
    return new Ledger(s, integration, payments);
  }

  @ParameterizedTest(name = "seed {0}")
  @ValueSource(longs = {11, 23, 47})
  void payoutStatusFilesAndBankStatements(long seed) {
    Ledger payoutLedger = depositLedger("AC-P" + seed, 16, amounts(seed, 16));
    Setup s = payoutLedger.setup();
    LocalDate payoutDate = lastBusinessDay();
    launchAssembly(s.ledgerId(), "USD", payoutDate);
    UUID payoutFile = launchFile(s.ledgerId(), "USD", payoutDate).payoutFileId().orElseThrow();
    String instructions =
        call(HttpMethod.GET, "/v1/payout-files/" + payoutFile, admin, Map.of(), null).text();
    PayoutBank.StatusFile status = new PayoutBank().process(instructions, seed, STATUS_RATES);
    JsonNode statusFile = uploaded(s.ledgerId(), "PAYOUT_STATUS", BANK, status.csv());
    assertThat(statusFile.path("status").asString())
        .as(statusFile.toString())
        .isEqualTo("RECONCILED");

    Map<String, String> truth = new LinkedHashMap<>();
    stream(payouts(s.ledgerId(), "")).forEach(p -> truth.put(p.path("id").asString(), NONE));
    for (JsonNode label : labels(status.labels())) {
      String outcome = label.path("outcome").asString();
      if (outcome.equals(PayoutOutcome.UNKNOWN_EXTRA.name())) {
        truth.put(label.path("extra").path("payout_id").asString(), outcome);
      } else {
        truth.put(label.path("payout_id").asString(), outcome);
      }
    }
    Map<String, Set<String>> classes = new HashMap<>();
    for (String row :
        rows(
            "SELECT l.payout_id, l.classification || ':' || l.status || ':'"
                + " || coalesce(l.return_reason, '') FROM ledger.payout_status_lines l"
                + " JOIN ledger.inbound_files f ON f.id = l.file_id WHERE f.ledger_id = ?",
            s.ledgerId())) {
      String[] f = row.split("\\|");
      classes.computeIfAbsent(f[0], k -> new HashSet<>()).add(f[1]);
    }
    Set<String> missing =
        new HashSet<>(
            rows(
                "SELECT subject_id::text FROM ledger.reconciliation_breaks"
                    + " WHERE ledger_id = ? AND kind = 'MISSING_IN_STATUS'",
                s.ledgerId()));
    Matrix statusMatrix = new Matrix();
    truth.forEach((payout, label) -> {
      Set<String> c = classes.getOrDefault(payout, Set.of());
      String predicted;
      if (missing.contains(payout)) {
        predicted = PayoutOutcome.MISSING.name();
      } else if (c.stream().anyMatch(x -> x.startsWith("DUPLICATE_IN_STATUS"))) {
        predicted = PayoutOutcome.DUPLICATE_LINE.name();
      } else if (c.stream().anyMatch(x -> x.startsWith("AMOUNT_MISMATCH"))) {
        predicted = PayoutOutcome.AMOUNT_ALTERED.name();
      } else if (c.stream().anyMatch(x -> x.startsWith("UNEXPECTED_IN_STATUS"))) {
        predicted = PayoutOutcome.UNKNOWN_EXTRA.name();
      } else if (c.equals(Set.of("APPLIED:RETURNED:ACCOUNT_CLOSED"))) {
        predicted = PayoutOutcome.RETURNED_ACCOUNT_CLOSED.name();
      } else if (c.equals(Set.of("APPLIED:RETURNED:INVALID_DESTINATION"))) {
        predicted = PayoutOutcome.RETURNED_INVALID_DESTINATION.name();
      } else if (c.equals(Set.of("APPLIED:PAID:"))) {
        predicted = NONE;
      } else {
        predicted = "UNRESOLVED";
      }
      statusMatrix.add(label, predicted);
    });
    record("Payout status files, seed " + seed, statusMatrix);

    Matrix bankMatrix = new Matrix();
    List<PaidPayout> paid = new ArrayList<>();
    for (JsonNode p : payouts(s.ledgerId(), "?status=PAID")) {
      paid.add(
          new PaidPayout(
              payoutId(p),
              new java.math.BigDecimal(p.path("amount").path("amount").asString())
                  .movePointRight(2)
                  .longValueExact()));
    }
    reconcileStatements(payoutLedger, paid, seed, bankMatrix);
    List<String> extraAmounts = amounts(seed * 31, 6);
    for (int i = 0; i < 6; i++) {
      Ledger deposits = depositLedger("AC-D" + seed + "-" + i, 1, List.of(extraAmounts.get(i)));
      reconcileStatements(deposits, List.of(), seed, bankMatrix);
    }
    record("Bank statements, seed " + seed, bankMatrix);

    assertThat(statusMatrix.planted()).isPositive();
    assertThat(bankMatrix.planted()).isPositive();
    assertThat(statusMatrix.correct())
        .as(statusMatrix.render("seed " + seed))
        .isEqualTo(statusMatrix.total());
    assertThat(bankMatrix.correct())
        .as(bankMatrix.render("seed " + seed))
        .isEqualTo(bankMatrix.total());
  }

  private void reconcileStatements(Ledger ledger, List<PaidPayout> paid, long seed, Matrix matrix) {
    Setup s = ledger.setup();
    SettlementTermsConfig terms = simulatorTerms("USD", 0, 0);
    List<BankStatementGenerator.Deposit> deposits =
        BankStatementGenerator.deposits(
            ledger.integration(), operationsOf(SIM_A, ledger.payments()), terms);
    LocalDate date =
        settlementDateOf(
            ledger.payments().stream().map(ReconciliationAccuracyIT::captureTransaction).toList());
    LocalDate next = UTC_CALENDAR.nextBusinessDay(date);
    String account = "ACC-" + s.ledgerId().toString().substring(0, 8);
    long opening = 0;
    List<JsonNode> labels = new ArrayList<>();
    for (LocalDate day : List.of(date, next)) {
      BankStatementGenerator.Statement statement =
          new BankStatementGenerator()
              .generate(
                  account,
                  "USD",
                  day,
                  opening,
                  deposits,
                  day.equals(date) ? paid : List.of(),
                  noFee(),
                  terms,
                  seed,
                  BANK_RATES);
      JsonNode file = uploaded(s.ledgerId(), "BANK_STATEMENT", BANK, statement.csv());
      assertThat(file.path("status").asString()).as(file.toString()).isEqualTo("RECONCILED");
      labels.addAll(labels(statement.labels()));
      opening = statement.closingMinor();
    }

    Map<String, String> truth = new LinkedHashMap<>();
    Map<String, Set<String>> booked = new HashMap<>();
    deposits.forEach(
        d -> truth.put(depositReference(ledger.integration(), d.settlementDate()), NONE));
    paid.forEach(p -> truth.put("PAYOUT:" + p.payoutId(), NONE));
    for (JsonNode label : labels) {
      String party = label.path("counterparty_reference").asString();
      truth.put(party, label.path("discrepancy").asString());
      Set<String> refs = booked.computeIfAbsent(party, k -> new HashSet<>());
      label.path("booked").forEach(b -> refs.add(b.path("bank_reference").asString()));
    }
    List<String[]> lines =
        rows(
                "SELECT l.bank_reference, l.counterparty_reference, l.classification, l.late"
                    + " FROM ledger.bank_statement_lines l JOIN ledger.inbound_files f"
                    + " ON f.id = l.file_id WHERE f.ledger_id = ?",
                s.ledgerId())
            .stream()
            .map(r -> r.split("\\|", -1))
            .toList();
    Map<String, String> missingBreaks = new HashMap<>();
    for (String row :
        rows(
            "SELECT b.kind, coalesce(p.payout_id::text, d.integration) FROM"
                + " ledger.reconciliation_breaks b"
                + " LEFT JOIN (SELECT id AS payout_id FROM ledger.payouts) p"
                + "   ON p.payout_id = b.subject_id AND b.kind = 'MISSING_PAYOUT_DEBIT'"
                + " LEFT JOIN (SELECT sb.id, 'STL:' || pi.code || ':'"
                + "   || to_char(sb.settlement_date, 'YYYYMMDD') AS integration"
                + "   FROM ledger.settlement_batches sb"
                + "   JOIN ledger.processor_integrations pi ON pi.id = sb.integration_id) d"
                + "   ON d.id = b.subject_id AND b.kind = 'MISSING_DEPOSIT'"
                + " WHERE b.ledger_id = ? AND b.kind IN ('MISSING_DEPOSIT', 'MISSING_PAYOUT_DEBIT')",
            s.ledgerId())) {
      String[] f = row.split("\\|");
      missingBreaks.put(f[1].startsWith("STL:") ? f[1] : "PAYOUT:" + f[1], f[0]);
    }

    truth.forEach((party, label) -> {
      Set<String> refs = booked.getOrDefault(party, Set.of());
      Set<String> c = new HashSet<>();
      boolean late = false;
      for (String[] line : lines) {
        if (line[1].equals(party) || refs.contains(line[0])) {
          c.add(line[2]);
          late |= line[3].equals("t");
        }
      }
      String predicted;
      String missing = missingBreaks.get(party);
      if ("MISSING_DEPOSIT".equals(missing)) {
        predicted = BankDiscrepancy.MISSING_DEPOSIT.name();
      } else if ("MISSING_PAYOUT_DEBIT".equals(missing)) {
        predicted = BankDiscrepancy.MISSING_PAYOUT_DEBIT.name();
      } else if (c.contains("DUPLICATE_LINE")) {
        predicted = BankDiscrepancy.DUPLICATE_LINE.name();
      } else if (c.contains("DEPOSIT_SPLIT")) {
        predicted = BankDiscrepancy.SPLIT_DEPOSIT.name();
      } else if (c.contains("DEPOSIT_AMOUNT_MISMATCH")) {
        predicted = BankDiscrepancy.DEPOSIT_AMOUNT_MISMATCH.name();
      } else if (c.contains("PAYOUT_AMOUNT_MISMATCH")) {
        predicted = BankDiscrepancy.PAYOUT_DEBIT_AMOUNT_MISMATCH.name();
      } else if (c.contains("UNEXPECTED_CREDIT")) {
        predicted = BankDiscrepancy.UNKNOWN_CREDIT.name();
      } else if (c.contains("UNEXPLAINED_FEE")) {
        predicted = BankDiscrepancy.UNEXPLAINED_FEE.name();
      } else if (late && c.equals(Set.of("DEPOSIT_MATCHED"))) {
        predicted = BankDiscrepancy.LATE_DEPOSIT.name();
      } else if (c.equals(Set.of("DEPOSIT_MATCHED")) || c.equals(Set.of("PAYOUT_MATCHED"))) {
        predicted = NONE;
      } else {
        predicted = "UNRESOLVED";
      }
      matrix.add(label, predicted);
    });
    assertVerifiesClean(s.ledgerId());
  }
}
