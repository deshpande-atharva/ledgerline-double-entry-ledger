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
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

class BankStatementGeneratorTest {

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

  private final BankStatementGenerator generator = new BankStatementGenerator();

  private static List<Deposit> deposits() {
    List<Deposit> deposits = new ArrayList<>();
    for (int i = 0; i < 120; i++) {
      deposits.add(new Deposit("sim-" + i, MONDAY, (i % 7 == 0 ? -1 : 1) * (5_000L + 13L * i)));
      deposits.add(new Deposit("sim-" + i, TUESDAY, 7_000L + 11L * i));
    }
    return deposits;
  }

  private static List<PaidPayout> payouts() {
    List<PaidPayout> paid = new ArrayList<>();
    for (int i = 0; i < 120; i++) {
      paid.add(new PaidPayout(new UUID(1, i), 2_000L + 17L * i));
    }
    return paid;
  }

  private Statement monday(long seed, Map<BankDiscrepancy, Double> rates) {
    return generator.generate(
        "ACC-1",
        "USD",
        MONDAY,
        1_000_000,
        deposits(),
        payouts(),
        new AgreedFee("SERVICE", 2_500),
        TERMS,
        seed,
        rates);
  }

  private static List<String[]> details(Statement s) {
    return s.csv().lines().filter(l -> l.startsWith("D,")).map(l -> l.split(",", -1)).toList();
  }

  private static List<JsonNode> labels(Statement s) {
    return s.labels().lines().map(JSON::readTree).toList();
  }

  private static Map<BankDiscrepancy, Double> allRates() {
    Map<BankDiscrepancy, Double> rates = new EnumMap<>(BankDiscrepancy.class);
    rates.put(BankDiscrepancy.MISSING_DEPOSIT, 0.08);
    rates.put(BankDiscrepancy.DEPOSIT_AMOUNT_MISMATCH, 0.08);
    rates.put(BankDiscrepancy.SPLIT_DEPOSIT, 0.08);
    rates.put(BankDiscrepancy.LATE_DEPOSIT, 0.08);
    rates.put(BankDiscrepancy.UNKNOWN_CREDIT, 0.08);
    rates.put(BankDiscrepancy.MISSING_PAYOUT_DEBIT, 0.08);
    rates.put(BankDiscrepancy.PAYOUT_DEBIT_AMOUNT_MISMATCH, 0.08);
    rates.put(BankDiscrepancy.DUPLICATE_LINE, 0.08);
    rates.put(BankDiscrepancy.UNEXPLAINED_FEE, 0.08);
    return rates;
  }

  @Test
  void theSameSeedWritesTheSameBytes() {
    assertThat(monday(7, allRates())).isEqualTo(monday(7, allRates()));
    assertThat(monday(8, allRates()).csv()).isNotEqualTo(monday(7, allRates()).csv());
  }

  @Test
  void withoutDiscrepanciesEveryDepositAndPayoutIsBookedOnceWithItsAmount() {
    Statement s = monday(3, Map.of());
    assertThat(s.labels()).isEmpty();
    Map<String, Long> booked = new HashMap<>();
    for (String[] d : details(s)) {
      assertThat(booked.put(d[5] + (d[5].equals("FEE") ? d[2] : ""), Long.parseLong(d[4])))
          .isNull();
    }
    for (Deposit d : deposits()) {
      if (d.settlementDate().equals(MONDAY)) {
        assertThat(booked).containsEntry(d.reference(), d.netMinor());
      } else {
        assertThat(booked).doesNotContainKey(d.reference());
      }
    }
    for (PaidPayout p : payouts()) {
      assertThat(booked).containsEntry("PAYOUT:" + p.payoutId(), -p.amountMinor());
    }
    assertThat(details(s).stream().filter(d -> d[5].equals("FEE")))
        .singleElement()
        .satisfies(d -> {
          assertThat(d[3]).startsWith("SERVICE");
          assertThat(d[4]).isEqualTo("-2500");
        });
    assertThat(s.lines()).isEqualTo(120 + 120 + 1);
  }

  @Test
  void theOpeningBalancePlusTheLinesIsTheClosingBalanceAndTheTrailerAgrees() {
    Statement s = monday(11, allRates());
    String[] header = s.csv().lines().findFirst().orElseThrow().split(",");
    assertThat(header)
        .containsExactly("H", "LLBANKSTMT-1", "ACC-1", "2027-01-04", "USD", "1000000");
    long credits = 0;
    long debits = 0;
    for (String[] d : details(s)) {
      long amount = Long.parseLong(d[4]);
      assertThat(amount).isNotZero();
      if (amount > 0) {
        credits += amount;
      } else {
        debits -= amount;
      }
    }
    String[] trailer = s.csv().lines().reduce((a, b) -> b).orElseThrow().split(",");
    assertThat(trailer)
        .containsExactly(
            "T",
            Integer.toString(details(s).size()),
            Long.toString(credits),
            Long.toString(debits),
            Long.toString(1_000_000 + credits - debits));
    assertThat(s.closingMinor()).isEqualTo(1_000_000 + credits - debits);
  }

  @Test
  void everyPlantedDiscrepancyIsLabeledWithTheLinesItBooked() {
    Statement s = monday(11, allRates());
    List<JsonNode> labels = labels(s);
    assertThat(labels.stream().map(l -> l.path("discrepancy").asString()).distinct())
        .containsExactlyInAnyOrder(
            "MISSING_DEPOSIT",
            "DEPOSIT_AMOUNT_MISMATCH",
            "SPLIT_DEPOSIT",
            "UNKNOWN_CREDIT",
            "MISSING_PAYOUT_DEBIT",
            "PAYOUT_DEBIT_AMOUNT_MISMATCH",
            "DUPLICATE_LINE",
            "UNEXPLAINED_FEE");
    for (JsonNode label : labels) {
      String party = label.path("counterparty_reference").asString();
      long expected = label.path("expected_minor").asLong();
      List<String[]> lines = details(s).stream().filter(d -> d[5].equals(party)).toList();
      JsonNode booked = label.path("booked");
      switch (label.path("discrepancy").asString()) {
        case "MISSING_DEPOSIT", "MISSING_PAYOUT_DEBIT" -> {
          assertThat(lines).isEmpty();
          assertThat(booked).isEmpty();
        }
        case "DEPOSIT_AMOUNT_MISMATCH", "PAYOUT_DEBIT_AMOUNT_MISMATCH" -> {
          assertThat(lines)
              .singleElement()
              .satisfies(d -> {
                assertThat(Long.parseLong(d[4])).isNotEqualTo(expected);
                assertThat(Long.signum(Long.parseLong(d[4]))).isEqualTo(Long.signum(expected));
              });
        }
        case "SPLIT_DEPOSIT" -> {
          assertThat(lines).hasSize(2);
          assertThat(lines.stream().mapToLong(d -> Long.parseLong(d[4])).sum()).isEqualTo(expected);
          assertThat(lines.get(0)[2]).isNotEqualTo(lines.get(1)[2]);
        }
        case "DUPLICATE_LINE" -> {
          assertThat(lines).hasSize(2);
          assertThat(lines.get(0)).containsExactly(lines.get(1));
          assertThat(Long.parseLong(lines.get(0)[4])).isEqualTo(expected);
        }
        case "UNKNOWN_CREDIT" -> {
          assertThat(booked).hasSize(2);
          String extra = booked.get(1).path("counterparty_reference").asString();
          assertThat(extra).startsWith("REF-");
          assertThat(booked.get(1).path("amount_minor").asLong()).isPositive();
        }
        case "UNEXPLAINED_FEE" -> {
          assertThat(booked).hasSize(2);
          assertThat(booked.get(1).path("counterparty_reference").asString()).isEqualTo("FEE");
          assertThat(booked.get(1).path("amount_minor").asLong()).isNegative();
          assertThat(
                  details(s).stream()
                      .filter(d -> d[2].equals(booked.get(1).path("bank_reference").asString())))
              .singleElement()
              .satisfies(d -> assertThat(d[3]).isEqualTo("UNEXPLAINED CHARGE"));
        }
        default -> throw new AssertionError(label);
      }
    }
  }

  @Test
  void aLateDepositLeavesItsOwnDateAndIsCreditedOnTheNextBusinessDay() {
    Map<BankDiscrepancy, Double> rates = Map.of(BankDiscrepancy.LATE_DEPOSIT, 0.3);
    List<Deposit> fridays = new ArrayList<>();
    LocalDate thursday = LocalDate.of(2026, 12, 31);
    for (int i = 0; i < 60; i++) {
      fridays.add(new Deposit("sim-" + i, thursday, 1_000L + i));
    }
    Statement own =
        generator.generate(
            "ACC-1", "USD", thursday, 0, fridays, List.of(), AgreedFee.NONE, TERMS, 5, rates);
    Statement next =
        generator.generate(
            "ACC-1", "USD", MONDAY, 0, fridays, List.of(), AgreedFee.NONE, TERMS, 5, rates);
    List<String> late =
        labels(next).stream().map(l -> l.path("counterparty_reference").asString()).toList();
    assertThat(late).isNotEmpty();
    assertThat(own.labels()).isEmpty();
    assertThat(details(own).stream().map(d -> d[5])).doesNotContainAnyElementsOf(late);
    assertThat(details(next))
        .allSatisfy(d -> {
          assertThat(late).contains(d[5]);
          assertThat(d[1]).isEqualTo("2027-01-04");
        });
    assertThat(details(own).size() + details(next).size()).isEqualTo(60);
  }

  @Test
  void depositsNetEachSettlementDateFromTheProcessorsOwnRecords() {
    List<SettledOperation> ops =
        List.of(
            new SettledOperation(
                Operation.CAPTURE,
                "k1",
                "a1",
                "c1",
                10_000,
                "USD",
                Instant.parse("2026-12-31T15:00:00Z")),
            new SettledOperation(
                Operation.REFUND,
                "k2",
                "a1",
                "r1",
                4_000,
                "USD",
                Instant.parse("2026-12-31T16:00:00Z")),
            new SettledOperation(
                Operation.CAPTURE,
                "k3",
                "a3",
                "c3",
                5_000,
                "EUR",
                Instant.parse("2026-12-31T15:00:00Z")),
            new SettledOperation(
                Operation.CAPTURE,
                "k4",
                "a4",
                "c4",
                1_000,
                "USD",
                Instant.parse("2027-01-04T15:00:00Z")));
    List<Deposit> deposits = BankStatementGenerator.deposits("sim-a", ops, TERMS);
    long thursdayFee = TERMS.feeFor(Operation.CAPTURE, 10_000);
    long mondayFee = TERMS.feeFor(Operation.CAPTURE, 1_000);
    assertThat(deposits)
        .containsExactly(
            new Deposit("sim-a", MONDAY, 10_000 - thursdayFee - 4_000),
            new Deposit("sim-a", TUESDAY, 1_000 - mondayFee));
  }

  @Test
  void ratesOfOneSubjectKindMaySumToAtMostOne() {
    assertThatThrownBy(() ->
            monday(
                1,
                Map.of(BankDiscrepancy.MISSING_DEPOSIT, 0.6, BankDiscrepancy.DUPLICATE_LINE, 0.5)))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> monday(1, Map.of(BankDiscrepancy.UNEXPLAINED_FEE, 1.5)))
        .isInstanceOf(IllegalArgumentException.class);
  }
}
