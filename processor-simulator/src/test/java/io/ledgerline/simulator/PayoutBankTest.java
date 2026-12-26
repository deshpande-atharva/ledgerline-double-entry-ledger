package io.ledgerline.simulator;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.EnumMap;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.Random;
import java.util.Set;
import java.util.UUID;
import java.util.stream.Collectors;
import org.junit.jupiter.api.Test;
import tools.jackson.databind.JsonNode;
import tools.jackson.databind.json.JsonMapper;

class PayoutBankTest {

  private static final JsonMapper JSON = JsonMapper.builder().build();
  private static final UUID FILE_ID = UUID.fromString("0f0f0f0f-0000-4000-8000-000000000001");
  private static final String TOKEN = "dtok_" + "abcdefghijklmnopqrstuvwx";

  private final PayoutBank bank = new PayoutBank();

  private record Payout(UUID id, String merchant, long minor) {}

  private static List<Payout> payouts(int n) {
    Random random = new Random(42);
    List<Payout> payouts = new ArrayList<>();
    for (int i = 0; i < n; i++) {
      payouts.add(
          new Payout(
              new UUID(random.nextLong(), random.nextLong()),
              "M-" + i,
              1 + Math.floorMod(random.nextLong(), 1_000_000)));
    }
    return payouts;
  }

  /** A payout file in the format Ledgerline writes, built here independently of it. */
  private static String file(List<Payout> payouts, int scale) {
    StringBuilder body = new StringBuilder();
    body.append("H,LLPAYOUT-1,").append(FILE_ID).append(",2027-01-04,USD\n");
    long total = 0;
    for (Payout p : payouts) {
      body.append("D,")
          .append(p.id())
          .append(',')
          .append(p.merchant())
          .append(',')
          .append(TOKEN)
          .append(",6789,")
          .append(BigDecimal.valueOf(p.minor(), scale).toPlainString())
          .append('\n');
      total += p.minor();
    }
    return body
        + "T,"
        + payouts.size()
        + ","
        + BigDecimal.valueOf(total, scale).toPlainString()
        + ","
        + PayoutBank.sha256(body.toString().getBytes(StandardCharsets.US_ASCII))
        + "\n";
  }

  private static List<String[]> details(String csv) {
    return Arrays.stream(csv.split("\n"))
        .filter(l -> l.startsWith("D,"))
        .map(l -> l.split(",", -1))
        .toList();
  }

  private static List<JsonNode> labels(String jsonl) {
    return jsonl.lines().map(JSON::readTree).toList();
  }

  @Test
  void aZeroRateReportsEveryInstructedPayoutPaidOnceWithItsAmount() {
    List<Payout> payouts = payouts(25);
    PayoutBank.StatusFile status = bank.process(file(payouts, 2), 7, Map.of());

    assertThat(status.labels()).isEmpty();
    assertThat(status.fileName()).isEqualTo("payout-status-" + FILE_ID);
    Map<String, String> reported =
        details(status.csv()).stream()
            .collect(Collectors.toMap(d -> d[1], d -> d[2] + " " + d[3] + " " + d[4]));
    assertThat(details(status.csv())).hasSize(25);
    for (Payout p : payouts) {
      assertThat(reported.get(p.id().toString()))
          .isEqualTo("PAID " + BigDecimal.valueOf(p.minor(), 2).toPlainString() + " ");
    }
    String[] lines = status.csv().split("\n");
    assertThat(lines[0])
        .isEqualTo("H,LLPAYOUTSTATUS-1," + FILE_ID + ",2027-01-04,USD,SIMBANK-0F0F0F0F");
    assertThat(lines[1]).isEqualTo(PayoutBank.COLUMNS);
    String[] trailer = lines[lines.length - 1].split(",");
    long total = payouts.stream().mapToLong(Payout::minor).sum();
    assertThat(trailer[1]).isEqualTo("25");
    assertThat(trailer[2]).isEqualTo(BigDecimal.valueOf(total, 2).toPlainString());
    assertThat(trailer[3]).isEqualTo("0.00");
    String body = status.csv().substring(0, status.csv().lastIndexOf("T,"));
    assertThat(trailer[4]).isEqualTo(PayoutBank.sha256(body.getBytes(StandardCharsets.US_ASCII)));
  }

  @Test
  void theSameFileAndSeedGiveTheSameStatusFileAndAnotherSeedDiffers() {
    String file = file(payouts(200), 2);
    Map<PayoutOutcome, Double> rates = new EnumMap<>(PayoutOutcome.class);
    for (PayoutOutcome o : PayoutOutcome.values()) {
      rates.put(o, 0.05);
    }
    PayoutBank.StatusFile a = bank.process(file, 11, rates);
    PayoutBank.StatusFile b = bank.process(file, 11, rates);
    PayoutBank.StatusFile c = bank.process(file, 12, rates);
    assertThat(b.csv()).isEqualTo(a.csv());
    assertThat(b.labels()).isEqualTo(a.labels());
    assertThat(c.csv()).isNotEqualTo(a.csv());
  }

  @Test
  void everyPlantedOutcomeIsLabeledAndVisibleInTheStatusFile() {
    List<Payout> payouts = payouts(600);
    Map<UUID, Long> instructed = new HashMap<>();
    payouts.forEach(p -> instructed.put(p.id(), p.minor()));
    Map<PayoutOutcome, Double> rates = new EnumMap<>(PayoutOutcome.class);
    for (PayoutOutcome o : PayoutOutcome.values()) {
      rates.put(o, 1.0 / 7);
    }
    PayoutBank.StatusFile status = bank.process(file(payouts, 0), 3, rates);
    List<JsonNode> labels = labels(status.labels());
    List<String[]> lines = details(status.csv());
    Map<String, Long> lineCount =
        lines.stream().collect(Collectors.groupingBy(d -> d[1], Collectors.counting()));

    assertThat(labels.stream().map(l -> l.path("outcome").asString()).collect(Collectors.toSet()))
        .containsExactlyInAnyOrderElementsOf(
            Arrays.stream(PayoutOutcome.values()).map(Enum::name).toList());
    Set<String> labeled =
        labels.stream().map(l -> l.path("payout_id").asString()).collect(Collectors.toSet());
    for (Payout p : payouts) {
      if (!labeled.contains(p.id().toString())) {
        assertThat(lineCount.get(p.id().toString())).isEqualTo(1);
      }
    }
    for (JsonNode label : labels) {
      assertThat(label.path("synthetic").asBoolean()).isTrue();
      String payout = label.path("payout_id").asString();
      long amount = instructed.get(UUID.fromString(payout));
      assertThat(label.path("expected").path("amount").asString()).isEqualTo(Long.toString(amount));
      List<String[]> own = lines.stream().filter(d -> d[1].equals(payout)).toList();
      switch (PayoutOutcome.valueOf(label.path("outcome").asString())) {
        case RETURNED_ACCOUNT_CLOSED ->
            assertThat(own)
                .singleElement()
                .satisfies(d -> {
                  assertThat(d[2]).isEqualTo("RETURNED");
                  assertThat(d[4]).isEqualTo("ACCOUNT_CLOSED");
                });
        case RETURNED_INVALID_DESTINATION ->
            assertThat(own)
                .singleElement()
                .satisfies(d -> {
                  assertThat(d[2]).isEqualTo("RETURNED");
                  assertThat(d[4]).isEqualTo("INVALID_DESTINATION");
                });
        case AMOUNT_ALTERED ->
            assertThat(own)
                .singleElement()
                .satisfies(d -> {
                  assertThat(d[2]).isEqualTo("PAID");
                  assertThat(Long.parseLong(d[3])).isPositive().isNotEqualTo(amount);
                  assertThat(label.path("reported").path("amount").asString()).isEqualTo(d[3]);
                });
        case MISSING -> {
          assertThat(own).isEmpty();
          assertThat(label.path("reported").isNull()).isTrue();
        }
        case DUPLICATE_LINE -> {
          assertThat(own).hasSize(2);
          assertThat(label.path("reported_count").asInt()).isEqualTo(2);
        }
        case UNKNOWN_EXTRA -> {
          assertThat(own).singleElement().satisfies(d -> assertThat(d[2]).isEqualTo("PAID"));
          String extra = label.path("extra").path("payout_id").asString();
          assertThat(instructed).doesNotContainKey(UUID.fromString(extra));
          assertThat(lines).filteredOn(d -> d[1].equals(extra)).hasSize(1);
        }
      }
    }
    String[] trailer = status.csv().lines().reduce((a, b) -> b).orElseThrow().split(",");
    assertThat(Integer.parseInt(trailer[1])).isEqualTo(lines.size()).isEqualTo(status.lines());
    long paid =
        lines.stream().filter(d -> d[2].equals("PAID")).mapToLong(d -> Long.parseLong(d[3])).sum();
    long returned =
        lines.stream()
            .filter(d -> d[2].equals("RETURNED"))
            .mapToLong(d -> Long.parseLong(d[3]))
            .sum();
    assertThat(Long.parseLong(trailer[2])).isEqualTo(paid);
    assertThat(Long.parseLong(trailer[3])).isEqualTo(returned);
  }

  @Test
  void aFileWhoseChecksumTrailerOrLinesAreWrongIsRefused() {
    String good = file(payouts(3), 2);
    assertThat(bank.parse(good).payouts()).hasSize(3);

    String tamperedBody = good.replaceFirst(",6789,", ",6780,");
    assertThatThrownBy(() -> bank.parse(tamperedBody))
        .isInstanceOf(IllegalArgumentException.class)
        .hasMessageContaining("checksum");
    String[] lines = good.split("\n");
    String[] trailer = lines[lines.length - 1].split(",");
    String body = good.substring(0, good.lastIndexOf("T,"));
    assertThatThrownBy(() -> bank.parse(body + "T,4," + trailer[2] + "," + trailer[3] + "\n"))
        .hasMessageContaining("counts");
    assertThatThrownBy(() -> bank.parse(body + "T,3,0.01," + trailer[3] + "\n"))
        .hasMessageContaining("total");
    assertThatThrownBy(() -> bank.parse(good.replace("LLPAYOUT-1", "LLPAYOUT-9")))
        .hasMessageContaining("version");
    assertThatThrownBy(() -> bank.parse(good.substring(0, good.length() - 1)))
        .hasMessageContaining("line feed");
  }

  @Test
  void aFileWithAnAccountNumberForADestinationIsRefused() {
    String withAccount = file(payouts(2), 2).replace(TOKEN, "021000021000123456789");
    assertThatThrownBy(() -> bank.parse(withAccount)).hasMessageContaining("destination");
  }

  @Test
  void ratesMustBeProbabilitiesSummingToAtMostOne() {
    String file = file(payouts(2), 2);
    assertThatThrownBy(() -> bank.process(file, 1, Map.of(PayoutOutcome.MISSING, 1.5)))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() ->
            bank.process(
                file, 1, Map.of(PayoutOutcome.MISSING, 0.6, PayoutOutcome.DUPLICATE_LINE, 0.6)))
        .isInstanceOf(IllegalArgumentException.class);
  }
}
