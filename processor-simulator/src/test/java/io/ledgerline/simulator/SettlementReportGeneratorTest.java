package io.ledgerline.simulator;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneId;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.EnumMap;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.stream.Collectors;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

class SettlementReportGeneratorTest {

  private static final JsonMapper JSON = JsonMapper.builder().build();
  private static final SettlementTermsConfig TERMS =
      new SettlementTermsConfig(
          "USD",
          ZoneId.of("America/New_York"),
          Set.of(LocalDate.of(2027, 1, 1)),
          LocalTime.of(17, 0),
          1,
          290,
          30,
          false);
  private static final LocalDate MONDAY = LocalDate.of(2027, 1, 4);
  private static final LocalDate TUESDAY = LocalDate.of(2027, 1, 5);

  private final SettlementReportGenerator generator = new SettlementReportGenerator();

  /**
   * 200 operations traded on Thursday 2026-12-31 (settling Monday) and Monday (settling Tuesday).
   */
  private static List<SettledOperation> operations() {
    List<SettledOperation> ops = new ArrayList<>();
    Instant thursday = Instant.parse("2026-12-31T15:00:00Z");
    Instant monday = Instant.parse("2027-01-04T15:00:00Z");
    for (int i = 0; i < 200; i++) {
      Instant at = (i % 2 == 0 ? thursday : monday).plusSeconds(i);
      boolean refund = i % 5 == 0;
      ops.add(
          new SettledOperation(
              refund ? Operation.REFUND : Operation.CAPTURE,
              "pay_" + i + (refund ? "_refund_1" : "_capture_1"),
              "auth_" + i,
              (refund ? "ref_" : "cap_") + i,
              1_000L + 37L * i,
              "USD",
              at));
    }
    return ops;
  }

  private static Map<Discrepancy, Double> uniform(double each) {
    Map<Discrepancy, Double> rates = new EnumMap<>(Discrepancy.class);
    for (Discrepancy d : Discrepancy.values()) {
      rates.put(d, each);
    }
    return rates;
  }

  private static List<String[]> details(String csv) {
    return Arrays.stream(csv.split("\n"))
        .filter(line -> line.startsWith("D,"))
        .map(line -> line.split(",", -1))
        .toList();
  }

  private static List<JsonNode> labels(String jsonl) {
    return jsonl.lines().map(JSON::readTree).toList();
  }

  @Test
  void theSameSeedProducesTheSameBytesAndAnotherSeedDiffers() {
    var first = generator.generate(operations(), TERMS, MONDAY, "B1", 42, uniform(0.1));
    var again = generator.generate(operations(), TERMS, MONDAY, "B1", 42, uniform(0.1));
    var other = generator.generate(operations(), TERMS, MONDAY, "B1", 43, uniform(0.1));

    assertThat(again.csvBytes()).isEqualTo(first.csvBytes());
    assertThat(again.labels()).isEqualTo(first.labels());
    assertThat(other.csv()).isNotEqualTo(first.csv());
  }

  @Test
  void theReportHasAVersionedHeaderColumnsAndATrailerMatchingItsRows() {
    var report = generator.generate(operations(), TERMS, MONDAY, "B1", 7, uniform(0.1));
    String[] lines = report.csv().split("\n");

    assertThat(lines[0]).isEqualTo("H,1,2027-01-04,USD,B1");
    assertThat(lines[1]).isEqualTo(SettlementReportGenerator.COLUMNS);
    List<String[]> rows = details(report.csv());
    long gross = rows.stream().mapToLong(r -> Long.parseLong(r[7])).sum();
    long fee = rows.stream().mapToLong(r -> Long.parseLong(r[8])).sum();
    long net = rows.stream().mapToLong(r -> Long.parseLong(r[9])).sum();
    assertThat(lines[lines.length - 1])
        .isEqualTo("T," + rows.size() + "," + gross + "," + fee + "," + net);
    assertThat(report.rows()).isEqualTo(rows.size());
    assertThat(rows)
        .allSatisfy(r ->
            assertThat(Long.parseLong(r[9]))
                .isEqualTo(Long.parseLong(r[7]) - Long.parseLong(r[8])));
  }

  @Test
  void withoutDiscrepanciesTheReportListsExactlyTheOperationsSettlingThatDay() {
    var report = generator.generate(operations(), TERMS, MONDAY, "B1", 7, Map.of());

    List<String[]> rows = details(report.csv());
    assertThat(report.labels()).isEmpty();
    assertThat(rows).hasSize(100);
    for (String[] row : rows) {
      int i = Integer.parseInt(row[4].split("_")[1]);
      assertThat(i % 2).isZero();
      long amount = 1_000L + 37L * i;
      boolean refund = i % 5 == 0;
      long gross = refund ? -amount : amount;
      long fee = refund ? 0 : TERMS.feeFor(Operation.CAPTURE, gross);
      assertThat(row[1]).isEqualTo("2027-01-04");
      assertThat(row[6]).isEqualTo(refund ? "REFUND" : "CAPTURE");
      assertThat(Long.parseLong(row[7])).isEqualTo(gross);
      assertThat(Long.parseLong(row[8])).isEqualTo(fee);
      assertThat(row[10]).isEqualTo("USD");
    }
  }

  @Test
  void everyPlantedDiscrepancyIsLabelledAndMatchesWhatTheReportShows() {
    var report = generator.generate(operations(), TERMS, MONDAY, "B1", 11, uniform(1.0 / 7));
    var tuesday = generator.generate(operations(), TERMS, TUESDAY, "B2", 11, uniform(1.0 / 7));

    List<String[]> rows = details(report.csv());
    Map<String, List<String[]>> byReference =
        rows.stream().collect(Collectors.groupingBy(r -> r[4]));
    List<JsonNode> labels = labels(report.labels());
    Map<String, Integer> kinds = new HashMap<>();
    for (JsonNode label : labels) {
      assertThat(label.path("synthetic").asBoolean()).isTrue();
      String kind = label.path("discrepancy").asString();
      kinds.merge(kind, 1, Integer::sum);
      String ref = label.path("merchant_reference").asString();
      List<String[]> reported = byReference.getOrDefault(ref, List.of());
      JsonNode expected = label.path("expected");
      switch (Discrepancy.valueOf(kind)) {
        case MISSING -> assertThat(reported).isEmpty();
        case DUPLICATED -> assertThat(reported).hasSize(2);
        case AMOUNT_MISMATCH -> {
          assertThat(reported).hasSize(1);
          assertThat(Long.parseLong(reported.get(0)[7]))
              .isNotEqualTo(expected.path("gross_minor").asLong());
        }
        case FEE_MISMATCH -> {
          assertThat(reported).hasSize(1);
          assertThat(Long.parseLong(reported.get(0)[8]))
              .isNotEqualTo(expected.path("fee_minor").asLong());
        }
        case CURRENCY_MISMATCH -> {
          assertThat(reported).hasSize(1);
          assertThat(reported.get(0)[10]).isNotEqualTo("USD");
        }
        case UNKNOWN_EXTRA -> {
          assertThat(reported).hasSize(1);
          assertThat(byReference.get(label.path("extra").path("merchant_reference").asString()))
              .hasSize(1);
        }
        case TIMING_SHIFT -> {
          if (label.path("direction").asString().equals("SHIFTED_OUT")) {
            assertThat(reported).isEmpty();
            assertThat(labels(tuesday.labels()))
                .anySatisfy(l -> {
                  assertThat(l.path("merchant_reference").asString()).isEqualTo(ref);
                  assertThat(l.path("direction").asString()).isEqualTo("SHIFTED_IN");
                });
          } else {
            assertThat(reported).hasSize(1);
            assertThat(reported.get(0)[1]).isEqualTo("2027-01-04");
            assertThat(expected.path("settlement_date").asString()).isNotEqualTo("2027-01-04");
          }
        }
      }
    }
    assertThat(kinds.keySet())
        .containsExactlyInAnyOrderElementsOf(
            Arrays.stream(Discrepancy.values()).map(Enum::name).toList());

    Set<String> labelled =
        labels.stream()
            .map(l -> l.path("merchant_reference").asString())
            .collect(Collectors.toSet());
    for (SettledOperation op : operations()) {
      if (!TERMS.settlementDate(op.appliedAt()).equals(MONDAY)
          || labelled.contains(op.merchantReference())) {
        continue;
      }
      long gross = op.operation() == Operation.REFUND ? -op.amountMinor() : op.amountMinor();
      assertThat(byReference.get(op.merchantReference()))
          .singleElement()
          .satisfies(r -> {
            assertThat(Long.parseLong(r[7])).isEqualTo(gross);
            assertThat(Long.parseLong(r[8])).isEqualTo(TERMS.feeFor(op.operation(), gross));
            assertThat(r[10]).isEqualTo("USD");
            assertThat(r[1]).isEqualTo("2027-01-04");
          });
    }
  }

  @Test
  void ratesOutsideTheirRangeOrSummingAboveOneAreRejected() {
    assertThatThrownBy(() ->
            generator.generate(
                operations(), TERMS, MONDAY, "B", 1, Map.of(Discrepancy.MISSING, 1.5)))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> generator.generate(operations(), TERMS, MONDAY, "B", 1, uniform(0.2)))
        .isInstanceOf(IllegalArgumentException.class);
  }

  @Test
  void theSimulatorsTermsDateItemsAndPriceThemIndependently() {
    assertThat(TERMS.settlementDate(Instant.parse("2026-12-31T21:59:59Z"))).isEqualTo(MONDAY);
    assertThat(TERMS.settlementDate(Instant.parse("2026-12-31T22:00:00Z"))).isEqualTo(TUESDAY);
    assertThat(TERMS.feeFor(Operation.CAPTURE, 10_000)).isEqualTo(320);
    assertThat(TERMS.feeFor(Operation.CAPTURE, 10)).isEqualTo(10);
    assertThat(TERMS.feeFor(Operation.REFUND, -10_000)).isZero();
  }
}
