package io.ledgerline.simulator;

import java.nio.charset.StandardCharsets;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.EnumMap;
import java.util.EnumSet;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Random;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ObjectNode;

/**
 * Writes the settlement report a processor would send for one settlement date and currency, from
 * the simulator's own record of applied captures and refunds, and plants seeded discrepancies in
 * it. Each planted discrepancy is written to a ground-truth label file.
 *
 * <p>Whether and how an operation is disturbed depends only on the seed and the operation's
 * merchant reference, not on which report is being written, so reports for consecutive dates agree
 * with each other: an operation shifted out of one date's report is the one shifted into the next
 * business day's report.
 *
 * <p>The report is CSV with one record type per line: {@code H} (format version, settlement date,
 * currency, batch reference), a column header line, {@code D} detail rows and a {@code T} trailer
 * (row count and the sums of the reported gross, fee and net). Amounts are signed integer minor
 * units: refunds have a negative gross and {@code net = gross - fee}.
 */
public final class SettlementReportGenerator {

  public static final int FORMAT_VERSION = 1;

  static final String COLUMNS =
      "record_type,settlement_date,batch_reference,processor_reference,merchant_reference,"
          + "authorization_reference,operation,gross_minor,fee_minor,net_minor,currency,captured_at";

  /** The merchant reference a row whose reference was dropped carries. */
  public static final String NOT_PROVIDED = "NOTPROVIDED";

  private static final List<String> OTHER_CURRENCIES = List.of("USD", "EUR", "GBP", "JPY");

  /**
   * A generated report: the CSV, the JSON Lines labels of planted discrepancies and of degraded
   * references, and the number of detail rows.
   */
  public record Report(
      String batchReference, String csv, String labels, String degradations, int rows) {

    public byte[] csvBytes() {
      return csv.getBytes(StandardCharsets.UTF_8);
    }
  }

  private record Row(
      LocalDate settlementDate,
      String processorReference,
      String merchantReference,
      String authorizationReference,
      Operation operation,
      long gross,
      long fee,
      String currency,
      String capturedAt) {}

  private final JsonMapper json = JsonMapper.builder().build();

  /**
   * The report for {@code date} in {@code currency}. {@code rates} gives, per discrepancy, the
   * probability that an operation carries it; at most one discrepancy is planted per operation, so
   * the rates may sum to at most 1.
   */
  public Report generate(
      List<SettledOperation> operations,
      SettlementTermsConfig terms,
      LocalDate date,
      String batchReference,
      long seed,
      Map<Discrepancy, Double> rates) {
    return generate(operations, terms, date, batchReference, seed, rates, Map.of());
  }

  /**
   * The report as above, with the merchant references of undisturbed rows degraded at {@code
   * degradation} rates. A dropped reference is written {@code NOTPROVIDED}; rows are never merged.
   */
  public Report generate(
      List<SettledOperation> operations,
      SettlementTermsConfig terms,
      LocalDate date,
      String batchReference,
      long seed,
      Map<Discrepancy, Double> rates,
      Map<ReferenceDegradation, Double> degradation) {
    Map<Discrepancy, Double> checked = validated(rates);
    Map<ReferenceDegradation, Double> degrade = ReferenceDegradation.validated(degradation);
    List<String> degradations = new ArrayList<>();
    List<SettledOperation> candidates =
        operations.stream()
            .filter(op -> op.currency().equals(terms.currency()))
            .filter(op -> {
              LocalDate own = terms.settlementDate(op.appliedAt());
              boolean shifted = decide(op, seed, checked).orElse(null) == Discrepancy.TIMING_SHIFT;
              return own.equals(date) || (shifted && terms.nextBusinessDay(own).equals(date));
            })
            .sorted(
                Comparator.comparing(SettledOperation::appliedAt)
                    .thenComparing(SettledOperation::merchantReference))
            .toList();

    List<Row> rows = new ArrayList<>();
    List<String> labels = new ArrayList<>();
    for (SettledOperation op : candidates) {
      LocalDate own = terms.settlementDate(op.appliedAt());
      long gross = op.operation() == Operation.REFUND ? -op.amountMinor() : op.amountMinor();
      long fee = terms.feeFor(op.operation(), gross);
      Row expected =
          new Row(
              own,
              op.processorReference(),
              op.merchantReference(),
              op.authorizationReference(),
              op.operation(),
              gross,
              fee,
              op.currency(),
              op.appliedAt().toString());
      Random random = randomFor(op, seed);
      random.nextDouble();
      Optional<Discrepancy> planted = decide(op, seed, checked);
      if (planted.isEmpty()) {
        Optional<ReferenceDegradation> degraded =
            ReferenceDegradation.decide(
                op.merchantReference(),
                seed,
                degrade,
                EnumSet.of(
                    ReferenceDegradation.DROPPED,
                    ReferenceDegradation.TRUNCATED,
                    ReferenceDegradation.TYPO));
        if (degraded.isEmpty()) {
          rows.add(expected);
          continue;
        }
        Random shape = ReferenceDegradation.random(op.merchantReference(), seed);
        String booked =
            switch (degraded.get()) {
              case DROPPED -> NOT_PROVIDED;
              case TRUNCATED -> ReferenceDegradation.truncated(shape, op.merchantReference());
              case TYPO -> ReferenceDegradation.typo(shape, op.merchantReference());
              case MERGED -> throw new IllegalStateException("report rows are never merged");
            };
        rows.add(withMerchantReference(expected, booked));
        degradations.add(degradationLabel(degraded.get(), expected, booked, date));
        continue;
      }
      Row reported =
          switch (planted.get()) {
            case MISSING -> null;
            case DUPLICATED, UNKNOWN_EXTRA -> expected;
            case AMOUNT_MISMATCH ->
                withGross(expected, gross + Long.signum(gross) * delta(random, gross));
            case FEE_MISMATCH -> withFee(expected, fee + delta(random, Math.max(fee, 10)));
            case TIMING_SHIFT -> own.equals(date) ? null : withDate(expected, date);
            case CURRENCY_MISMATCH -> withCurrency(expected, otherCurrency(random, op.currency()));
          };
      if (reported != null) {
        rows.add(reported);
      }
      if (planted.get() == Discrepancy.DUPLICATED) {
        rows.add(reported);
      }
      Row extra = null;
      if (planted.get() == Discrepancy.UNKNOWN_EXTRA) {
        String suffix = Long.toHexString(random.nextLong());
        long extraGross = 1 + Math.floorMod(random.nextLong(), Math.max(1, Math.abs(gross) * 2));
        extra =
            new Row(
                date,
                "unk_" + suffix,
                "sim_unknown_" + suffix,
                "auth_unknown_" + suffix,
                Operation.CAPTURE,
                extraGross,
                terms.feeFor(Operation.CAPTURE, extraGross),
                op.currency(),
                op.appliedAt().toString());
        rows.add(extra);
      }
      labels.add(label(planted.get(), expected, reported, extra, date));
    }

    StringBuilder csv = new StringBuilder();
    csv.append("H,")
        .append(FORMAT_VERSION)
        .append(',')
        .append(date)
        .append(',')
        .append(terms.currency())
        .append(',')
        .append(batchReference)
        .append('\n');
    csv.append(COLUMNS).append('\n');
    long grossTotal = 0;
    long feeTotal = 0;
    for (Row row : rows) {
      csv.append(
              String.join(
                  ",",
                  "D",
                  row.settlementDate().toString(),
                  batchReference,
                  row.processorReference(),
                  row.merchantReference(),
                  row.authorizationReference(),
                  row.operation().name(),
                  Long.toString(row.gross()),
                  Long.toString(row.fee()),
                  Long.toString(Math.subtractExact(row.gross(), row.fee())),
                  row.currency(),
                  row.capturedAt()))
          .append('\n');
      grossTotal = Math.addExact(grossTotal, row.gross());
      feeTotal = Math.addExact(feeTotal, row.fee());
    }
    csv.append("T,")
        .append(rows.size())
        .append(',')
        .append(grossTotal)
        .append(',')
        .append(feeTotal)
        .append(',')
        .append(Math.subtractExact(grossTotal, feeTotal))
        .append('\n');
    StringBuilder labelFile = new StringBuilder();
    labels.forEach(line -> labelFile.append(line).append('\n'));
    StringBuilder degradationFile = new StringBuilder();
    degradations.forEach(line -> degradationFile.append(line).append('\n'));
    return new Report(
        batchReference,
        csv.toString(),
        labelFile.toString(),
        degradationFile.toString(),
        rows.size());
  }

  private static Map<Discrepancy, Double> validated(Map<Discrepancy, Double> rates) {
    Map<Discrepancy, Double> copy = new EnumMap<>(Discrepancy.class);
    double sum = 0;
    for (Map.Entry<Discrepancy, Double> entry : rates.entrySet()) {
      double rate = entry.getValue() == null ? 0 : entry.getValue();
      if (!(rate >= 0 && rate <= 1)) {
        throw new IllegalArgumentException("a discrepancy rate is between 0 and 1");
      }
      copy.put(entry.getKey(), rate);
      sum += rate;
    }
    if (sum > 1 + 1e-9) {
      throw new IllegalArgumentException("discrepancy rates sum to at most 1");
    }
    return copy;
  }

  private static Optional<Discrepancy> decide(
      SettledOperation op, long seed, Map<Discrepancy, Double> rates) {
    double draw = randomFor(op, seed).nextDouble();
    double cumulative = 0;
    for (Discrepancy discrepancy : Discrepancy.values()) {
      cumulative += rates.getOrDefault(discrepancy, 0.0);
      if (draw < cumulative) {
        return Optional.of(discrepancy);
      }
    }
    return Optional.empty();
  }

  private static Random randomFor(SettledOperation op, long seed) {
    return new Random(seed * 0x9E3779B97F4A7C15L ^ op.merchantReference().hashCode());
  }

  private static long delta(Random random, long magnitude) {
    return 1 + Math.floorMod(random.nextLong(), Math.max(1, Math.abs(magnitude) / 10));
  }

  private static String otherCurrency(Random random, String actual) {
    List<String> others = OTHER_CURRENCIES.stream().filter(c -> !c.equals(actual)).toList();
    return others.get(random.nextInt(others.size()));
  }

  private static Row withMerchantReference(Row r, String reference) {
    return new Row(
        r.settlementDate(),
        r.processorReference(),
        reference,
        r.authorizationReference(),
        r.operation(),
        r.gross(),
        r.fee(),
        r.currency(),
        r.capturedAt());
  }

  private String degradationLabel(
      ReferenceDegradation degradation, Row expected, String booked, LocalDate reportDate) {
    ObjectNode label = json.createObjectNode();
    label.put("synthetic", true);
    label.put("degradation", degradation.name());
    label.put("report_date", reportDate.toString());
    label.put("booked_merchant_reference", booked);
    label.put("merchant_reference", expected.merchantReference());
    label.set("expected", rowJson(expected));
    return json.writeValueAsString(label);
  }

  private static Row withGross(Row r, long gross) {
    return new Row(
        r.settlementDate(),
        r.processorReference(),
        r.merchantReference(),
        r.authorizationReference(),
        r.operation(),
        gross,
        r.fee(),
        r.currency(),
        r.capturedAt());
  }

  private static Row withFee(Row r, long fee) {
    return new Row(
        r.settlementDate(),
        r.processorReference(),
        r.merchantReference(),
        r.authorizationReference(),
        r.operation(),
        r.gross(),
        fee,
        r.currency(),
        r.capturedAt());
  }

  private static Row withDate(Row r, LocalDate date) {
    return new Row(
        date,
        r.processorReference(),
        r.merchantReference(),
        r.authorizationReference(),
        r.operation(),
        r.gross(),
        r.fee(),
        r.currency(),
        r.capturedAt());
  }

  private static Row withCurrency(Row r, String currency) {
    return new Row(
        r.settlementDate(),
        r.processorReference(),
        r.merchantReference(),
        r.authorizationReference(),
        r.operation(),
        r.gross(),
        r.fee(),
        currency,
        r.capturedAt());
  }

  private String label(
      Discrepancy discrepancy, Row expected, Row reported, Row extra, LocalDate reportDate) {
    ObjectNode label = json.createObjectNode();
    label.put("synthetic", true);
    label.put("discrepancy", discrepancy.name());
    label.put("report_date", reportDate.toString());
    label.put("merchant_reference", expected.merchantReference());
    label.put("processor_reference", expected.processorReference());
    label.put("operation", expected.operation().name());
    label.set("expected", rowJson(expected));
    if (discrepancy == Discrepancy.TIMING_SHIFT) {
      label.put("direction", reported == null ? "SHIFTED_OUT" : "SHIFTED_IN");
    }
    if (discrepancy == Discrepancy.UNKNOWN_EXTRA) {
      label.set("reported", rowJson(expected));
      label.set("extra", rowJson(extra));
    } else if (reported == null) {
      label.putNull("reported");
    } else {
      label.set("reported", rowJson(reported));
    }
    if (discrepancy == Discrepancy.DUPLICATED) {
      label.put("reported_count", 2);
    }
    return json.writeValueAsString(label);
  }

  private ObjectNode rowJson(Row row) {
    ObjectNode node = json.createObjectNode();
    node.put("settlement_date", row.settlementDate().toString());
    node.put("processor_reference", row.processorReference());
    node.put("merchant_reference", row.merchantReference());
    node.put("operation", row.operation().name());
    node.put("gross_minor", row.gross());
    node.put("fee_minor", row.fee());
    node.put("net_minor", Math.subtractExact(row.gross(), row.fee()));
    node.put("currency", row.currency());
    return node;
  }
}
