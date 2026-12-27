package io.ledgerline.simulator;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import io.ledgerline.simulator.BankStatementGenerator.AgreedFee;
import io.ledgerline.simulator.BankStatementGenerator.Deposit;
import io.ledgerline.simulator.BankStatementGenerator.PaidPayout;
import io.ledgerline.simulator.BankStatementGenerator.Statement;
import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.ZoneId;
import java.util.ArrayList;
import java.util.EnumMap;
import java.util.HashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

class ReferenceDegradationTest {

  private static final JsonMapper JSON = JsonMapper.builder().build();
  private static final SettlementTermsConfig TERMS =
      new SettlementTermsConfig(
          "USD", ZoneId.of("America/New_York"), Set.of(), LocalTime.of(17, 0), 1, 290, 30, false);
  private static final LocalDate MONDAY = LocalDate.of(2027, 1, 4);

  private final BankStatementGenerator bank = new BankStatementGenerator();
  private final SettlementReportGenerator reports = new SettlementReportGenerator();

  private static List<Deposit> deposits() {
    List<Deposit> deposits = new ArrayList<>();
    for (int i = 0; i < 150; i++) {
      deposits.add(new Deposit("sim-" + i, MONDAY, (i % 7 == 0 ? -1 : 1) * (5_000L + 13L * i)));
    }
    return deposits;
  }

  private static List<PaidPayout> payouts() {
    List<PaidPayout> paid = new ArrayList<>();
    for (int i = 0; i < 150; i++) {
      paid.add(new PaidPayout(new UUID(1, i), 2_000L + 17L * i));
    }
    return paid;
  }

  private static Map<BankDiscrepancy, Double> business() {
    Map<BankDiscrepancy, Double> rates = new EnumMap<>(BankDiscrepancy.class);
    rates.put(BankDiscrepancy.MISSING_DEPOSIT, 0.05);
    rates.put(BankDiscrepancy.SPLIT_DEPOSIT, 0.05);
    rates.put(BankDiscrepancy.UNKNOWN_CREDIT, 0.05);
    rates.put(BankDiscrepancy.PAYOUT_DEBIT_AMOUNT_MISMATCH, 0.05);
    rates.put(BankDiscrepancy.DUPLICATE_LINE, 0.05);
    return rates;
  }

  private static Map<ReferenceDegradation, Double> degradation(double each) {
    Map<ReferenceDegradation, Double> rates = new EnumMap<>(ReferenceDegradation.class);
    for (ReferenceDegradation d : ReferenceDegradation.values()) {
      rates.put(d, each);
    }
    return rates;
  }

  private Statement statement(long seed, Map<ReferenceDegradation, Double> degradation) {
    return bank.generate(
        "ACC-1",
        "USD",
        MONDAY,
        1_000_000,
        deposits(),
        payouts(),
        new AgreedFee("SERVICE", 2_500),
        TERMS,
        seed,
        business(),
        degradation);
  }

  private static List<JsonNode> jsonl(String text) {
    return text.lines().map(JSON::readTree).toList();
  }

  @Test
  void withoutDegradationTheStatementIsTheOneWithoutTheParameter() {
    Statement plain =
        bank.generate(
            "ACC-1",
            "USD",
            MONDAY,
            1_000_000,
            deposits(),
            payouts(),
            new AgreedFee("SERVICE", 2_500),
            TERMS,
            11,
            business());
    assertThat(statement(11, Map.of())).isEqualTo(plain);
    assertThat(plain.degradations()).isEmpty();
  }

  @Test
  void degradationLeavesThePlantedDiscrepanciesAndTheBalancesAlone() {
    Statement plain = statement(23, Map.of());
    Statement degraded = statement(23, degradation(0.1));
    assertThat(degraded.labels()).isEqualTo(plain.labels());
    assertThat(degraded.closingMinor()).isEqualTo(plain.closingMinor());
    assertThat(degraded).isEqualTo(statement(23, degradation(0.1)));
    assertThat(degraded.csv()).isNotEqualTo(plain.csv());
  }

  @Test
  void everyDegradedLineIsLabelledWithTheReferencesAndAmountsItStandsFor() {
    Statement s = statement(47, degradation(0.1));
    Set<String> disturbed = new HashSet<>();
    for (JsonNode label : jsonl(s.labels())) {
      disturbed.add(label.path("counterparty_reference").asString());
    }
    Map<String, String[]> booked = new java.util.HashMap<>();
    s.csv()
        .lines()
        .filter(l -> l.startsWith("D,"))
        .map(l -> l.split(",", -1))
        .forEach(d -> booked.put(d[2], d));
    List<JsonNode> labels = jsonl(s.degradations());
    Set<ReferenceDegradation> seen = new HashSet<>();
    for (JsonNode label : labels) {
      ReferenceDegradation kind =
          ReferenceDegradation.valueOf(label.path("degradation").asString());
      seen.add(kind);
      String[] line = booked.get(label.path("bank_reference").asString());
      assertThat(line).isNotNull();
      String party = line[5];
      assertThat(party).isEqualTo(label.path("booked_counterparty_reference").asString());
      assertThat(Long.parseLong(line[4])).isEqualTo(label.path("amount_minor").asLong());
      List<JsonNode> truth = new ArrayList<>();
      label.path("true").forEach(truth::add);
      long sum = 0;
      for (JsonNode t : truth) {
        String reference = t.path("counterparty_reference").asString();
        assertThat(disturbed).doesNotContain(reference);
        sum += t.path("amount_minor").asLong();
      }
      assertThat(sum).isEqualTo(label.path("amount_minor").asLong());
      String original = truth.getFirst().path("counterparty_reference").asString();
      switch (kind) {
        case DROPPED -> assertThat(party).isEmpty();
        case TRUNCATED -> {
          assertThat(original).startsWith(party);
          assertThat(party.length()).isBetween(3, original.length() - 1);
        }
        case TYPO -> {
          assertThat(party).hasSameSizeAs(original).isNotEqualToIgnoringCase(original);
          int differences = 0;
          for (int i = 0; i < party.length(); i++) {
            if (Character.toLowerCase(party.charAt(i))
                != Character.toLowerCase(original.charAt(i))) {
              differences++;
            }
          }
          assertThat(differences).isEqualTo(1);
        }
        case MERGED -> {
          assertThat(truth).hasSize(2);
          assertThat(truth)
              .allMatch(t -> t.path("counterparty_reference").asString().startsWith("STL:"));
          assertThat(party).isIn("", original);
        }
      }
    }
    assertThat(seen).containsExactlyInAnyOrder(ReferenceDegradation.values());
    assertThat(s.camt053()).isNotEmpty();
  }

  @Test
  void ratesAreValidated() {
    assertThatThrownBy(() -> statement(1, Map.of(ReferenceDegradation.TYPO, 1.5)))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> statement(1, degradation(0.3)))
        .isInstanceOf(IllegalArgumentException.class)
        .hasMessageContaining("sum");
  }

  private static List<SettledOperation> operations() {
    List<SettledOperation> ops = new ArrayList<>();
    Instant thursday = Instant.parse("2026-12-31T15:00:00Z");
    for (int i = 0; i < 200; i++) {
      ops.add(
          new SettledOperation(
              Operation.CAPTURE,
              "pay_" + i + "_capture_1",
              "auth_" + i,
              "cap_" + i,
              1_000L + 37L * i,
              "USD",
              thursday.plusSeconds(i)));
    }
    return ops;
  }

  @Test
  void reportRowsAreDegradedAndLabelledWithoutDisturbingThePlantedDiscrepancies() {
    Map<Discrepancy, Double> rates = Map.of(Discrepancy.AMOUNT_MISMATCH, 0.1);
    LocalDate date = TERMS.settlementDate(Instant.parse("2026-12-31T15:00:00Z"));
    SettlementReportGenerator.Report plain =
        reports.generate(operations(), TERMS, date, "SIM-1", 5, rates);
    SettlementReportGenerator.Report degraded =
        reports.generate(
            operations(),
            TERMS,
            date,
            "SIM-1",
            5,
            rates,
            Map.of(
                ReferenceDegradation.DROPPED, 0.1,
                ReferenceDegradation.TRUNCATED, 0.1,
                ReferenceDegradation.TYPO, 0.1,
                ReferenceDegradation.MERGED, 0.1));
    assertThat(degraded.labels()).isEqualTo(plain.labels());
    assertThat(degraded.rows()).isEqualTo(plain.rows());
    assertThat(plain.degradations()).isEmpty();
    Set<String> references = new HashSet<>();
    degraded
        .csv()
        .lines()
        .filter(l -> l.startsWith("D,"))
        .forEach(l -> references.add(l.split(",", -1)[4]));
    Set<ReferenceDegradation> seen = new HashSet<>();
    for (JsonNode label : jsonl(degraded.degradations())) {
      ReferenceDegradation kind =
          ReferenceDegradation.valueOf(label.path("degradation").asString());
      seen.add(kind);
      String booked = label.path("booked_merchant_reference").asString();
      String original = label.path("merchant_reference").asString();
      assertThat(references).contains(booked).doesNotContain(original);
      if (kind == ReferenceDegradation.DROPPED) {
        assertThat(booked).isEqualTo(SettlementReportGenerator.NOT_PROVIDED);
      }
    }
    assertThat(seen)
        .containsExactlyInAnyOrder(
            ReferenceDegradation.DROPPED,
            ReferenceDegradation.TRUNCATED,
            ReferenceDegradation.TYPO);
  }
}
