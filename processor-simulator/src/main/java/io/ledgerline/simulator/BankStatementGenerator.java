package io.ledgerline.simulator;

import java.time.LocalDate;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.Comparator;
import java.util.EnumMap;
import java.util.List;
import java.util.Locale;
import java.util.Map;
import java.util.Optional;
import java.util.Random;
import java.util.TreeMap;
import java.util.UUID;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ArrayNode;
import tools.jackson.databind.node.ObjectNode;

/**
 * Writes the statement a bank would send for one account, currency and date: credits for processor
 * deposits, debits for the payouts it paid, and its own fee lines, with seeded discrepancies
 * planted and each one written to a ground-truth label file.
 *
 * <p>Deposits come from the simulator's own record of what each processor owes per settlement date,
 * never from the platform's batches; paid payouts come from the bank's own status files. Whether
 * and how a deposit or payout is disturbed depends only on the seed and its reference, so
 * consecutive statements agree: a late deposit left out of one date's statement is the one credited
 * on the next business day's.
 *
 * <p>The format is {@code LLBANKSTMT-1}: a header {@code H,LLBANKSTMT-1,account,date,currency,
 * openingMinor}, a column line, {@code D,valueDate,bankReference,description,amountMinor,
 * counterpartyReference} lines (credits positive) and a trailer {@code T,count,creditsMinor,
 * debitsMinor,closingMinor}. Counterparty references are {@code STL:<integration>:<yyyyMMdd>} for a
 * deposit, {@code PAYOUT:<payoutId>} for a payout debit and {@code FEE} for a bank fee. The same
 * statement is also written as camt.053.001.08 by {@link Camt053Writer}.
 */
public final class BankStatementGenerator {

  public static final String FORMAT_VERSION = "LLBANKSTMT-1";
  static final String COLUMNS =
      "record_type,value_date,bank_reference,description,amount_minor,counterparty_reference";

  private static final DateTimeFormatter DAY = DateTimeFormatter.BASIC_ISO_DATE;

  /** What one processor owes for one settlement date: the net of its captures, refunds and fees. */
  public record Deposit(String integrationCode, LocalDate settlementDate, long netMinor) {

    String reference() {
      return "STL:" + integrationCode + ":" + DAY.format(settlementDate);
    }
  }

  /** A payout the bank paid on the statement date. */
  public record PaidPayout(UUID payoutId, long amountMinor) {}

  /** The bank's agreed fee for the statement, booked as one line; zero books none. */
  public record AgreedFee(String descriptionPrefix, long amountMinor) {

    public static final AgreedFee NONE = new AgreedFee("", 0);
  }

  /**
   * A generated statement in both formats, the JSON Lines labels and the closing balance. The two
   * formats carry the same lines.
   */
  public record Statement(
      String fileName, String csv, String camt053, String labels, int lines, long closingMinor) {

    public String content(StatementFormat format) {
      return switch (format) {
        case LLBANKSTMT -> csv;
        case CAMT_053 -> camt053;
      };
    }
  }

  private record Line(
      LocalDate valueDate, String bankReference, String description, long amount, String party) {}

  private final JsonMapper json = JsonMapper.builder().build();

  /**
   * The deposits each settlement date owes under {@code terms}, from the processor's own record of
   * applied captures and refunds. Dates that net to zero move no money and are left out.
   */
  public static List<Deposit> deposits(
      String integrationCode, List<SettledOperation> operations, SettlementTermsConfig terms) {
    Map<LocalDate, Long> nets = new TreeMap<>();
    for (SettledOperation op : operations) {
      if (!op.currency().equals(terms.currency())) {
        continue;
      }
      long gross = op.operation() == Operation.REFUND ? -op.amountMinor() : op.amountMinor();
      long net = Math.subtractExact(gross, terms.feeFor(op.operation(), gross));
      nets.merge(terms.settlementDate(op.appliedAt()), net, Math::addExact);
    }
    return nets.entrySet().stream()
        .filter(e -> e.getValue() != 0)
        .map(e -> new Deposit(integrationCode, e.getKey(), e.getValue()))
        .toList();
  }

  /**
   * The statement for {@code date}. {@code deposits} may hold any settlement dates: the statement
   * credits those of {@code date}, and late ones of the previous business day under {@code terms}.
   * {@code rates} gives, per discrepancy, the probability that a deposit or payout carries it; at
   * most one is planted per subject, so the rates of one subject kind may sum to at most 1.
   */
  public Statement generate(
      String account,
      String currency,
      LocalDate date,
      long openingMinor,
      List<Deposit> deposits,
      List<PaidPayout> paid,
      AgreedFee fee,
      SettlementTermsConfig terms,
      long seed,
      Map<BankDiscrepancy, Double> rates) {
    Map<BankDiscrepancy, Double> checked = validated(rates);
    List<Line> lines = new ArrayList<>();
    List<String> labels = new ArrayList<>();
    int[] sequence = {0};
    List<Deposit> due =
        deposits.stream()
            .filter(d -> {
              boolean late =
                  decide(d.reference(), BankDiscrepancy.Subject.DEPOSIT, seed, checked).orElse(null)
                      == BankDiscrepancy.LATE_DEPOSIT;
              return d.settlementDate().equals(date)
                  || (late && terms.nextBusinessDay(d.settlementDate()).equals(date));
            })
            .sorted(Comparator.comparing(Deposit::reference))
            .toList();
    for (Deposit d : due) {
      Random random = randomFor(d.reference(), seed);
      random.nextDouble();
      Optional<BankDiscrepancy> planted =
          decide(d.reference(), BankDiscrepancy.Subject.DEPOSIT, seed, checked);
      String description = "PROCESSOR SETTLEMENT " + d.integrationCode();
      Line expected =
          new Line(date, reference(date, sequence), description, d.netMinor(), d.reference());
      if (planted.isEmpty()) {
        lines.add(expected);
        continue;
      }
      List<Line> booked = new ArrayList<>();
      switch (planted.get()) {
        case MISSING_DEPOSIT -> {}
        case LATE_DEPOSIT -> {
          if (d.settlementDate().equals(date)) {
            continue;
          }
          booked.add(expected);
        }
        case DEPOSIT_AMOUNT_MISMATCH ->
            booked.add(withAmount(expected, altered(random, d.netMinor())));
        case SPLIT_DEPOSIT -> {
          if (Math.abs(d.netMinor()) < 2) {
            lines.add(expected);
            continue;
          }
          long first =
              Long.signum(d.netMinor())
                  * (1 + Math.floorMod(random.nextLong(), Math.abs(d.netMinor()) - 1));
          booked.add(withAmount(expected, first));
          booked.add(
              new Line(
                  date,
                  reference(date, sequence),
                  description,
                  Math.subtractExact(d.netMinor(), first),
                  d.reference()));
        }
        case DUPLICATE_LINE -> {
          booked.add(expected);
          booked.add(expected);
        }
        case UNKNOWN_CREDIT -> {
          booked.add(expected);
          booked.add(
              new Line(
                  date,
                  reference(date, sequence),
                  "INCOMING TRANSFER",
                  1 + Math.floorMod(random.nextLong(), Math.max(1, Math.abs(d.netMinor()))),
                  "REF-" + Long.toHexString(random.nextLong()).toUpperCase(Locale.ROOT)));
        }
        default -> throw new IllegalStateException(planted.get() + " is not a deposit discrepancy");
      }
      lines.addAll(booked);
      labels.add(label(planted.get(), date, d.reference(), d.netMinor(), booked));
    }
    List<PaidPayout> payouts =
        paid.stream().sorted(Comparator.comparing(p -> p.payoutId().toString())).toList();
    for (PaidPayout p : payouts) {
      String party = "PAYOUT:" + p.payoutId();
      Random random = randomFor(party, seed);
      random.nextDouble();
      Optional<BankDiscrepancy> planted =
          decide(party, BankDiscrepancy.Subject.PAYOUT, seed, checked);
      Line expected =
          new Line(date, reference(date, sequence), "MERCHANT PAYOUT", -p.amountMinor(), party);
      if (planted.isEmpty()) {
        lines.add(expected);
        continue;
      }
      List<Line> booked = new ArrayList<>();
      switch (planted.get()) {
        case MISSING_PAYOUT_DEBIT -> {}
        case PAYOUT_DEBIT_AMOUNT_MISMATCH ->
            booked.add(withAmount(expected, -altered(random, p.amountMinor())));
        case DUPLICATE_LINE -> {
          booked.add(expected);
          booked.add(expected);
        }
        case UNEXPLAINED_FEE -> {
          booked.add(expected);
          booked.add(
              new Line(
                  date,
                  reference(date, sequence),
                  "UNEXPLAINED CHARGE",
                  -(1 + Math.floorMod(random.nextLong(), 1000L)),
                  "FEE"));
        }
        default -> throw new IllegalStateException(planted.get() + " is not a payout discrepancy");
      }
      lines.addAll(booked);
      labels.add(label(planted.get(), date, party, -p.amountMinor(), booked));
    }
    if (fee.amountMinor() > 0) {
      lines.add(
          new Line(
              date,
              reference(date, sequence),
              fee.descriptionPrefix() + " ACCOUNT FEE",
              -fee.amountMinor(),
              "FEE"));
    }

    StringBuilder csv = new StringBuilder();
    csv.append(
            String.join(
                ",",
                "H",
                FORMAT_VERSION,
                account,
                date.toString(),
                currency,
                Long.toString(openingMinor)))
        .append('\n');
    csv.append(COLUMNS).append('\n');
    long credits = 0;
    long debits = 0;
    for (Line line : lines) {
      csv.append(
              String.join(
                  ",",
                  "D",
                  line.valueDate().toString(),
                  line.bankReference(),
                  line.description(),
                  Long.toString(line.amount()),
                  line.party()))
          .append('\n');
      if (line.amount() > 0) {
        credits = Math.addExact(credits, line.amount());
      } else {
        debits = Math.addExact(debits, -line.amount());
      }
    }
    long closing = Math.subtractExact(Math.addExact(openingMinor, credits), debits);
    csv.append(
            String.join(
                ",",
                "T",
                Integer.toString(lines.size()),
                Long.toString(credits),
                Long.toString(debits),
                Long.toString(closing)))
        .append('\n');
    StringBuilder labelFile = new StringBuilder();
    labels.forEach(l -> labelFile.append(l).append('\n'));
    String camt =
        Camt053Writer.write(
            account,
            currency,
            date,
            openingMinor,
            closing,
            lines.stream()
                .map(l ->
                    new Camt053Writer.Entry(
                        l.valueDate(), l.bankReference(), l.description(), l.amount(), l.party()))
                .toList());
    return new Statement(
        "statement-" + account + "-" + currency + "-" + DAY.format(date),
        csv.toString(),
        camt,
        labelFile.toString(),
        lines.size(),
        closing);
  }

  private static String reference(LocalDate date, int[] sequence) {
    sequence[0]++;
    return "SIMBANK-" + DAY.format(date) + "-" + String.format(Locale.ROOT, "%05d", sequence[0]);
  }

  private static Line withAmount(Line line, long amount) {
    return new Line(
        line.valueDate(), line.bankReference(), line.description(), amount, line.party());
  }

  private static long altered(Random random, long amount) {
    long magnitude = Math.abs(amount);
    long delta = 1 + Math.floorMod(random.nextLong(), Math.max(1, magnitude / 10));
    boolean down = random.nextBoolean() && magnitude > delta;
    long changed = down ? magnitude - delta : Math.addExact(magnitude, delta);
    return amount < 0 ? -changed : changed;
  }

  private static Map<BankDiscrepancy, Double> validated(Map<BankDiscrepancy, Double> rates) {
    Map<BankDiscrepancy, Double> checked = new EnumMap<>(BankDiscrepancy.class);
    rates.forEach((d, r) -> {
      if (r == null || r.isNaN() || r < 0 || r > 1) {
        throw new IllegalArgumentException("rate of " + d + " must be within 0..1");
      }
      checked.put(d, r);
    });
    for (BankDiscrepancy.Subject kind :
        List.of(BankDiscrepancy.Subject.DEPOSIT, BankDiscrepancy.Subject.PAYOUT)) {
      double sum =
          checked.entrySet().stream()
              .filter(e -> e.getKey().appliesTo(kind))
              .mapToDouble(Map.Entry::getValue)
              .sum();
      if (sum > 1.0) {
        throw new IllegalArgumentException("the " + kind + " rates sum to more than 1");
      }
    }
    return checked;
  }

  private static Optional<BankDiscrepancy> decide(
      String reference,
      BankDiscrepancy.Subject kind,
      long seed,
      Map<BankDiscrepancy, Double> rates) {
    double draw = randomFor(reference, seed).nextDouble();
    double cumulative = 0;
    for (BankDiscrepancy discrepancy : BankDiscrepancy.values()) {
      if (!discrepancy.appliesTo(kind)) {
        continue;
      }
      cumulative += rates.getOrDefault(discrepancy, 0.0);
      if (draw < cumulative) {
        return Optional.of(discrepancy);
      }
    }
    return Optional.empty();
  }

  private static Random randomFor(String reference, long seed) {
    long h = seed * 0x9E3779B97F4A7C15L ^ reference.hashCode();
    h = (h ^ (h >>> 33)) * 0xFF51AFD7ED558CCDL;
    h = (h ^ (h >>> 33)) * 0xC4CEB9FE1A85EC53L;
    return new Random(h ^ (h >>> 33));
  }

  private String label(
      BankDiscrepancy discrepancy,
      LocalDate date,
      String counterparty,
      long expectedMinor,
      List<Line> booked) {
    ObjectNode label = json.createObjectNode();
    label.put("synthetic", true);
    label.put("discrepancy", discrepancy.name());
    label.put("statement_date", date.toString());
    label.put("counterparty_reference", counterparty);
    label.put("expected_minor", expectedMinor);
    ArrayNode lines = label.putArray("booked");
    for (Line line : booked) {
      ObjectNode node = lines.addObject();
      node.put("bank_reference", line.bankReference());
      node.put("amount_minor", line.amount());
      node.put("counterparty_reference", line.party());
    }
    return json.writeValueAsString(label);
  }
}
