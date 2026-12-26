package io.ledgerline.simulator;

import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.EnumMap;
import java.util.HashSet;
import java.util.HexFormat;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Random;
import java.util.Set;
import java.util.UUID;
import java.util.regex.Pattern;
import tools.jackson.databind.json.JsonMapper;
import tools.jackson.databind.node.ObjectNode;

/**
 * A simulated bank that receives a payout instruction file and answers with a payout status file,
 * from the file alone: it validates the header, every detail line and the trailer, including the
 * SHA-256 of the body, then reports each payout PAID unless a seeded outcome is planted for it.
 * Each planted outcome is written to a ground-truth label file. All data is synthetic.
 *
 * <p>The instruction file ({@code LLPAYOUT-1}) has a header {@code H,version,fileId,payoutDate,
 * currency}, one line per payout {@code D,payoutId,merchantReference,destinationToken,last4,
 * amount} and a trailer {@code T,count,total,bodySha256}; amounts are decimal major units.
 *
 * <p>The status file ({@code LLPAYOUTSTATUS-1}) has a header {@code H,version,payoutFileId,
 * payoutDate,currency,bankReference}, a column header line, one line per reported payout {@code
 * D,payoutId,status,amount,returnReason} and a trailer {@code T,count,paidTotal,returnedTotal,
 * bodySha256}, where the body is every line before the trailer.
 *
 * <p>Whether and how a payout is disturbed depends only on the seed and the payout id, so the same
 * file and seed always produce the same status file.
 */
public final class PayoutBank {

  public static final String INSTRUCTION_VERSION = "LLPAYOUT-1";
  public static final String STATUS_VERSION = "LLPAYOUTSTATUS-1";
  static final String COLUMNS = "record_type,payout_id,status,amount,return_reason";

  private static final Pattern TOKEN = Pattern.compile("^dtok_[a-z0-9]{24}$");
  private static final Pattern LAST4 = Pattern.compile("^[0-9]{4}$");
  private static final Pattern CURRENCY = Pattern.compile("^[A-Z]{3}$");
  private static final Pattern AMOUNT = Pattern.compile("^[0-9]+(\\.[0-9]+)?$");
  private static final Pattern SHA256 = Pattern.compile("^[0-9a-f]{64}$");

  /** A validated instruction file. */
  public record InstructionFile(
      UUID fileId, LocalDate payoutDate, String currency, int scale, List<Instruction> payouts) {}

  /** One instructed payout; the amount is in minor units at the file's scale. */
  public record Instruction(
      UUID payoutId,
      String merchantReference,
      String destinationToken,
      String last4,
      long amount) {}

  /** A status file, its label file and the number of status lines. */
  public record StatusFile(String fileName, String csv, String labels, int lines) {}

  private record Line(UUID payoutId, String status, long amount, String returnReason) {}

  private final JsonMapper json = JsonMapper.builder().build();

  /**
   * Validates an instruction file.
   *
   * @throws IllegalArgumentException naming the first problem found
   */
  public InstructionFile parse(String content) {
    if (!content.endsWith("\n")) {
      throw new IllegalArgumentException("the file does not end with a line feed");
    }
    String[] lines = content.substring(0, content.length() - 1).split("\n", -1);
    if (lines.length < 2) {
      throw new IllegalArgumentException("the file needs a header and a trailer");
    }
    String[] header = lines[0].split(",", -1);
    if (header.length != 5 || !header[0].equals("H")) {
      throw new IllegalArgumentException("malformed header");
    }
    if (!header[1].equals(INSTRUCTION_VERSION)) {
      throw new IllegalArgumentException("unsupported format version " + header[1]);
    }
    UUID fileId = UUID.fromString(header[2]);
    LocalDate date = LocalDate.parse(header[3]);
    if (!CURRENCY.matcher(header[4]).matches()) {
      throw new IllegalArgumentException("malformed currency " + header[4]);
    }
    Integer scale = null;
    List<Instruction> payouts = new ArrayList<>();
    Set<UUID> seen = new HashSet<>();
    long total = 0;
    for (int i = 1; i < lines.length - 1; i++) {
      String[] d = lines[i].split(",", -1);
      if (d.length != 6 || !d[0].equals("D")) {
        throw new IllegalArgumentException("malformed detail line " + (i + 1));
      }
      UUID payoutId = UUID.fromString(d[1]);
      if (!seen.add(payoutId)) {
        throw new IllegalArgumentException("payout " + payoutId + " is instructed twice");
      }
      if (d[2].isBlank()) {
        throw new IllegalArgumentException("line " + (i + 1) + " has no merchant reference");
      }
      if (!TOKEN.matcher(d[3]).matches()) {
        throw new IllegalArgumentException("line " + (i + 1) + " has a malformed destination");
      }
      if (!LAST4.matcher(d[4]).matches()) {
        throw new IllegalArgumentException("line " + (i + 1) + " has malformed last digits");
      }
      BigDecimal amount = decimal(d[5]);
      if (scale == null) {
        scale = amount.scale();
      } else if (scale != amount.scale()) {
        throw new IllegalArgumentException("line " + (i + 1) + " has a different scale");
      }
      long minor = amount.unscaledValue().longValueExact();
      if (minor <= 0) {
        throw new IllegalArgumentException("line " + (i + 1) + " instructs no money");
      }
      total = Math.addExact(total, minor);
      payouts.add(new Instruction(payoutId, d[2], d[3], d[4], minor));
    }
    if (payouts.isEmpty()) {
      throw new IllegalArgumentException("the file instructs no payouts");
    }
    String[] trailer = lines[lines.length - 1].split(",", -1);
    if (trailer.length != 4 || !trailer[0].equals("T")) {
      throw new IllegalArgumentException("malformed trailer");
    }
    if (Integer.parseInt(trailer[1]) != payouts.size()) {
      throw new IllegalArgumentException(
          "the trailer counts " + trailer[1] + " payouts; the file has " + payouts.size());
    }
    BigDecimal trailerTotal = decimal(trailer[2]);
    if (trailerTotal.scale() != scale || trailerTotal.unscaledValue().longValueExact() != total) {
      throw new IllegalArgumentException("the trailer total differs from the payouts");
    }
    String body = content.substring(0, content.length() - lines[lines.length - 1].length() - 1);
    if (!SHA256.matcher(trailer[3]).matches()
        || !trailer[3].equals(sha256(body.getBytes(StandardCharsets.US_ASCII)))) {
      throw new IllegalArgumentException("the body checksum does not match");
    }
    return new InstructionFile(fileId, date, header[4], scale, List.copyOf(payouts));
  }

  /**
   * The status file for {@code content}. {@code rates} gives, per outcome, the probability that a
   * payout carries it; at most one outcome is planted per payout, so the rates sum to at most 1.
   */
  public StatusFile process(String content, long seed, Map<PayoutOutcome, Double> rates) {
    InstructionFile file = parse(content);
    Map<PayoutOutcome, Double> checked = validated(rates);
    List<Line> reported = new ArrayList<>();
    List<String> labels = new ArrayList<>();
    for (Instruction payout : file.payouts()) {
      Random random = randomFor(payout.payoutId(), seed);
      Optional<PayoutOutcome> planted = decide(random.nextDouble(), checked);
      Line paid = new Line(payout.payoutId(), "PAID", payout.amount(), "");
      if (planted.isEmpty()) {
        reported.add(paid);
        continue;
      }
      Line line =
          switch (planted.get()) {
            case RETURNED_ACCOUNT_CLOSED ->
                new Line(payout.payoutId(), "RETURNED", payout.amount(), "ACCOUNT_CLOSED");
            case RETURNED_INVALID_DESTINATION ->
                new Line(payout.payoutId(), "RETURNED", payout.amount(), "INVALID_DESTINATION");
            case AMOUNT_ALTERED -> new Line(payout.payoutId(), "PAID", altered(random, payout), "");
            case MISSING -> null;
            case UNKNOWN_EXTRA, DUPLICATE_LINE -> paid;
          };
      if (line != null) {
        reported.add(line);
      }
      if (planted.get() == PayoutOutcome.DUPLICATE_LINE) {
        reported.add(line);
      }
      Line extra = null;
      if (planted.get() == PayoutOutcome.UNKNOWN_EXTRA) {
        extra =
            new Line(
                new UUID(random.nextLong(), random.nextLong()),
                "PAID",
                1 + Math.floorMod(random.nextLong(), payout.amount() * 2),
                "");
        reported.add(extra);
      }
      labels.add(label(planted.get(), file, payout, line, extra));
    }

    String bankReference = "SIMBANK-" + file.fileId().toString().substring(0, 8).toUpperCase();
    StringBuilder body = new StringBuilder();
    body.append(
            String.join(
                ",",
                "H",
                STATUS_VERSION,
                file.fileId().toString(),
                file.payoutDate().toString(),
                file.currency(),
                bankReference))
        .append('\n');
    body.append(COLUMNS).append('\n');
    long paidTotal = 0;
    long returnedTotal = 0;
    for (Line line : reported) {
      body.append(
              String.join(
                  ",",
                  "D",
                  line.payoutId().toString(),
                  line.status(),
                  format(line.amount(), file.scale()),
                  line.returnReason()))
          .append('\n');
      if (line.status().equals("PAID")) {
        paidTotal = Math.addExact(paidTotal, line.amount());
      } else {
        returnedTotal = Math.addExact(returnedTotal, line.amount());
      }
    }
    String csv =
        body
            + String.join(
                ",",
                "T",
                Integer.toString(reported.size()),
                format(paidTotal, file.scale()),
                format(returnedTotal, file.scale()),
                sha256(body.toString().getBytes(StandardCharsets.US_ASCII)))
            + "\n";
    StringBuilder labelFile = new StringBuilder();
    labels.forEach(l -> labelFile.append(l).append('\n'));
    return new StatusFile(
        "payout-status-" + file.fileId(), csv, labelFile.toString(), reported.size());
  }

  private static BigDecimal decimal(String text) {
    if (!AMOUNT.matcher(text).matches()) {
      throw new IllegalArgumentException("malformed amount " + text);
    }
    return new BigDecimal(text);
  }

  private static String format(long minor, int scale) {
    return BigDecimal.valueOf(minor, scale).toPlainString();
  }

  private static long altered(Random random, Instruction payout) {
    long delta = 1 + Math.floorMod(random.nextLong(), Math.max(1, payout.amount() / 10));
    boolean down = random.nextBoolean() && payout.amount() > delta;
    return down ? payout.amount() - delta : Math.addExact(payout.amount(), delta);
  }

  private static Map<PayoutOutcome, Double> validated(Map<PayoutOutcome, Double> rates) {
    Map<PayoutOutcome, Double> copy = new EnumMap<>(PayoutOutcome.class);
    double sum = 0;
    for (Map.Entry<PayoutOutcome, Double> entry : rates.entrySet()) {
      double rate = entry.getValue() == null ? 0 : entry.getValue();
      if (!(rate >= 0 && rate <= 1)) {
        throw new IllegalArgumentException("an outcome rate is between 0 and 1");
      }
      copy.put(entry.getKey(), rate);
      sum += rate;
    }
    if (sum > 1 + 1e-9) {
      throw new IllegalArgumentException("outcome rates sum to at most 1");
    }
    return copy;
  }

  private static Optional<PayoutOutcome> decide(double draw, Map<PayoutOutcome, Double> rates) {
    double cumulative = 0;
    for (PayoutOutcome outcome : PayoutOutcome.values()) {
      cumulative += rates.getOrDefault(outcome, 0.0);
      if (draw < cumulative) {
        return Optional.of(outcome);
      }
    }
    return Optional.empty();
  }

  private static Random randomFor(UUID payoutId, long seed) {
    return new Random(seed * 0x9E3779B97F4A7C15L ^ payoutId.hashCode());
  }

  static String sha256(byte[] bytes) {
    try {
      return HexFormat.of().formatHex(MessageDigest.getInstance("SHA-256").digest(bytes));
    } catch (NoSuchAlgorithmException e) {
      throw new IllegalStateException("SHA-256 is unavailable", e);
    }
  }

  private String label(
      PayoutOutcome outcome, InstructionFile file, Instruction payout, Line reported, Line extra) {
    ObjectNode label = json.createObjectNode();
    label.put("synthetic", true);
    label.put("outcome", outcome.name());
    label.put("payout_file_id", file.fileId().toString());
    label.put("payout_id", payout.payoutId().toString());
    label.put("merchant_reference", payout.merchantReference());
    ObjectNode expected = label.putObject("expected");
    expected.put("status", "PAID");
    expected.put("amount", format(payout.amount(), file.scale()));
    if (reported == null) {
      label.putNull("reported");
    } else {
      label.set("reported", lineJson(reported, file.scale()));
    }
    if (extra != null) {
      label.set("extra", lineJson(extra, file.scale()));
    }
    if (outcome == PayoutOutcome.DUPLICATE_LINE) {
      label.put("reported_count", 2);
    }
    return json.writeValueAsString(label);
  }

  private ObjectNode lineJson(Line line, int scale) {
    ObjectNode node = json.createObjectNode();
    node.put("payout_id", line.payoutId().toString());
    node.put("status", line.status());
    node.put("amount", format(line.amount(), scale));
    if (line.returnReason().isEmpty()) {
      node.putNull("return_reason");
    } else {
      node.put("return_reason", line.returnReason());
    }
    return node;
  }
}
