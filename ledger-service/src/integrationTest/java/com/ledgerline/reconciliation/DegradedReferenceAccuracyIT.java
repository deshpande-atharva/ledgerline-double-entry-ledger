package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;

import io.ledgerline.simulator.BankStatementGenerator;
import io.ledgerline.simulator.ReferenceDegradation;
import io.ledgerline.simulator.StatementFormat;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.EnumMap;
import java.util.HashMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.Set;
import java.util.TreeMap;
import java.util.UUID;
import java.util.stream.Stream;
import org.junit.jupiter.api.AfterAll;
import org.junit.jupiter.params.ParameterizedTest;
import org.junit.jupiter.params.provider.Arguments;
import org.junit.jupiter.params.provider.MethodSource;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

/**
 * Measures matching under degraded references: for each seed, degradation rate and statement
 * format, a ledger with settlement deposits on consecutive business days and paid payouts (some of
 * equal amounts) gets a bank statement whose references the simulator degraded, and every line's
 * outcome is compared with the subjects the simulator labelled as its truth. An automatic match to
 * anything but the true subject fails the test. The table is written to {@code
 * build/reports/reference-degradation-accuracy.md}.
 */
class DegradedReferenceAccuracyIT extends ReconciliationTestSupport {

  private static final JsonMapper JSON = JsonMapper.builder().build();
  private static final Map<String, Cell> CELLS = new TreeMap<>();
  private static final int INTEGRATIONS = 3;
  private static final int PAYMENTS_PER_INTEGRATION = 5;
  private static final List<String> AMOUNTS =
      List.of("25.00", "40.00", "40.00", "75.00", "75.00", "90.10");

  /** One grid cell's counts. */
  static final class Cell {
    int lines;
    int degraded;
    int automatic;
    int correctAutomatic;
    int falseAutomatic;
    int ambiguous;
    int ambiguousWithTruth;
    int unmatched;

    String row(String key) {
      return "| %s | %d | %d | %d | %d | %s | %s | %s | %s | %s |"
          .formatted(
              key,
              lines,
              degraded,
              automatic,
              falseAutomatic,
              ratio(correctAutomatic, automatic),
              ratio(correctAutomatic, lines),
              ratio(ambiguous, lines),
              ratio(ambiguousWithTruth, ambiguous),
              ratio(unmatched, lines));
    }

    private static String ratio(int numerator, int denominator) {
      return denominator == 0 ? "n/a" : "%.3f".formatted((double) numerator / denominator);
    }
  }

  static Stream<Arguments> grid() {
    List<Arguments> out = new ArrayList<>();
    for (long seed : new long[] {11, 23, 47}) {
      for (int percent : new int[] {0, 10, 30}) {
        for (StatementFormat format : StatementFormat.values()) {
          out.add(Arguments.of(seed, percent, format));
        }
      }
    }
    return out.stream();
  }

  private static Map<ReferenceDegradation, Double> rates(int percent) {
    Map<ReferenceDegradation, Double> rates = new EnumMap<>(ReferenceDegradation.class);
    for (ReferenceDegradation d : ReferenceDegradation.values()) {
      rates.put(d, percent / 100.0 / ReferenceDegradation.values().length);
    }
    return rates;
  }

  private static synchronized void record(String key, Cell cell) {
    CELLS.put(key, cell);
  }

  @AfterAll
  static void writeReport() throws IOException {
    StringBuilder s =
        new StringBuilder(
            "## Matching under degraded references (synthetic, simulator-generated)\n\n"
                + "| seed / rate / format | lines | degraded | automatic | false automatic"
                + " | precision | recall | ambiguity rate | candidate recall | unmatched rate |\n"
                + "|---|---|---|---|---|---|---|---|---|---|\n");
    CELLS.forEach((key, cell) -> s.append(cell.row(key)).append('\n'));
    Path report = Path.of("build", "reports", "reference-degradation-accuracy.md");
    Files.createDirectories(report.getParent());
    Files.writeString(report, s.toString(), StandardCharsets.UTF_8);
    System.out.println(s);
  }

  @ParameterizedTest(name = "seed {0}, {1}%, {2}")
  @MethodSource("grid")
  void degradedReferencesNeverMatchTheWrongSubject(long seed, int percent, StatementFormat format) {
    String prefix = "AH" + seed + "R" + percent + (format == StatementFormat.CAMT_053 ? "C" : "S");
    Random random = new Random(seed * 1_000 + percent);
    List<List<String>> amounts = new ArrayList<>();
    for (int i = 0; i < INTEGRATIONS; i++) {
      List<String> mine = new ArrayList<>();
      for (int j = 0; j < PAYMENTS_PER_INTEGRATION; j++) {
        mine.add(AMOUNTS.get(random.nextInt(AMOUNTS.size())));
      }
      amounts.add(mine);
    }
    MultiBatchLedger ledger = multiBatchLedger(prefix, amounts, true);
    UUID ledgerId = ledger.setup().ledgerId();
    Map<String, LocalDate> batchDate = new HashMap<>();
    for (String row :
        rows(
            "SELECT g.code, b.settlement_date::text FROM ledger.settlement_batches b"
                + " JOIN ledger.processor_integrations g ON g.id = b.integration_id"
                + " WHERE b.ledger_id = ?",
            ledgerId)) {
      String[] f = row.split("\\|");
      batchDate.put(f[0], LocalDate.parse(f[1]));
    }
    List<BankStatementGenerator.Deposit> deposits =
        deposits(ledger).stream()
            .map(d ->
                new BankStatementGenerator.Deposit(
                    d.integrationCode(), batchDate.get(d.integrationCode()), d.netMinor()))
            .toList();
    List<LocalDate> dates = batchDate.values().stream().sorted().toList();
    LocalDate statementDate = dates.get(dates.size() / 2);
    BankStatementGenerator.Statement statement =
        new BankStatementGenerator()
            .generate(
                "ACC-" + prefix,
                "USD",
                statementDate,
                0,
                deposits,
                paidPayouts(ledgerId),
                noFee(),
                simulatorTerms("USD", 0, 0),
                seed,
                Map.of(),
                rates(percent));
    JsonNode file = uploaded(ledgerId, "BANK_STATEMENT", BANK, statement.content(format));
    assertThat(file.path("status").asString()).as(file.toString()).isEqualTo("RECONCILED");

    Map<String, Set<String>> truthByLine = new HashMap<>();
    for (String l : statement.degradations().lines().filter(x -> !x.isBlank()).toList()) {
      JsonNode label = JSON.readTree(l);
      Set<String> truth = new HashSet<>();
      label.path("true").forEach(t -> truth.add(t.path("counterparty_reference").asString()));
      truthByLine.put(label.path("bank_reference").asString(), truth);
    }
    Map<String, String> referenceOfBatch = new HashMap<>();
    for (String row :
        rows(
            "SELECT b.id::text, 'STL:' || g.code || ':' || to_char(b.settlement_date, 'YYYYMMDD')"
                + " FROM ledger.settlement_batches b JOIN ledger.processor_integrations g"
                + " ON g.id = b.integration_id WHERE b.ledger_id = ?",
            ledgerId)) {
      String[] f = row.split("\\|");
      referenceOfBatch.put(f[0], f[1]);
    }
    Map<String, List<Set<String>>> candidatesByLine = new HashMap<>();
    for (String row :
        rows(
            "SELECT l.bank_reference, c.subject_type, array_to_string(c.subject_ids, ',')"
                + " FROM ledger.reconciliation_match_candidates c"
                + " JOIN ledger.reconciliation_breaks b ON b.id = c.break_id"
                + " JOIN ledger.bank_statement_lines l ON l.id = b.line_id"
                + " WHERE b.ledger_id = ?",
            ledgerId)) {
      String[] f = row.split("\\|");
      Set<String> subjects = new HashSet<>();
      for (String id : f[2].split(",")) {
        subjects.add(f[1].equals("PAYOUT") ? "PAYOUT:" + id : referenceOfBatch.get(id));
      }
      candidatesByLine.computeIfAbsent(f[0], k -> new ArrayList<>()).add(subjects);
    }

    Cell cell = new Cell();
    for (String row :
        rows(
            "SELECT l.bank_reference, coalesce(l.counterparty_reference, ''), l.classification,"
                + " coalesce(l.matched_batch_id::text, ''), coalesce(l.matched_payout_id::text, '')"
                + " FROM ledger.bank_statement_lines l WHERE l.file_id = ?",
            fileId(file))) {
      String[] f = row.split("\\|", -1);
      Set<String> truth = truthByLine.get(f[0]);
      if (truth != null) {
        cell.degraded++;
      } else {
        truth = Set.of(f[1]);
      }
      cell.lines++;
      String matched =
          !f[3].isEmpty() ? referenceOfBatch.get(f[3]) : !f[4].isEmpty() ? "PAYOUT:" + f[4] : null;
      if (matched != null) {
        cell.automatic++;
        if (truth.equals(Set.of(matched))) {
          cell.correctAutomatic++;
        } else {
          cell.falseAutomatic++;
        }
      } else if (f[2].equals("AMBIGUOUS_MATCH")) {
        cell.ambiguous++;
        if (candidatesByLine.getOrDefault(f[0], List.of()).contains(truth)) {
          cell.ambiguousWithTruth++;
        }
      } else {
        cell.unmatched++;
      }
    }
    String key = "%d / %d%% / %s".formatted(seed, percent, format);
    record(key, cell);

    assertThat(cell.lines).isPositive();
    assertThat(cell.falseAutomatic).as(cell.row(key)).isZero();
    if (percent == 0) {
      assertThat(cell.degraded).isZero();
      assertThat(cell.correctAutomatic).as(cell.row(key)).isEqualTo(cell.lines);
    }
    assertVerifiesClean(ledgerId);
  }
}
