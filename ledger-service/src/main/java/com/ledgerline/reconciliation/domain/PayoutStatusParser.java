package com.ledgerline.reconciliation.domain;

import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.HexFormat;
import java.util.List;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.Set;
import java.util.UUID;
import java.util.regex.Pattern;

/**
 * Validates and parses a bank payout status file ({@code LLPAYOUTSTATUS-1}): a header {@code
 * H,version,payoutFileId,payoutDate,currency,bankReference}, a fixed column line, {@code
 * D,payoutId,status,amount,returnReason} lines and a trailer {@code
 * T,count,paidTotal,returnedTotal,bodySha256}, where the body is every line before the trailer.
 * Amounts are decimal major units with exactly the currency's number of decimals.
 */
public final class PayoutStatusParser {

  public static final String FORMAT_VERSION = "LLPAYOUTSTATUS-1";
  public static final String COLUMNS = "record_type,payout_id,status,amount,return_reason";

  private static final Pattern REFERENCE = Pattern.compile("^[A-Za-z0-9._-]{1,64}$");
  private static final Pattern SHA256 = Pattern.compile("^[0-9a-f]{64}$");
  private static final Set<String> REASONS =
      Set.of("ACCOUNT_CLOSED", "INVALID_DESTINATION", "DESTINATION_FROZEN", "OTHER");

  private PayoutStatusParser() {}

  public static ParsedFile parse(byte[] content, Currencies currencies) {
    List<String> lines = FileText.lines(content);
    if (lines.size() < 3) {
      throw new FileRejection(
          RejectReason.MALFORMED_TRAILER,
          "a status file has a header, a column line and a trailer");
    }
    String[] h = FileText.fields(lines.getFirst());
    if (h.length != 6 || !h[0].equals("H")) {
      throw new FileRejection(RejectReason.MALFORMED_HEADER, "the header is not H,version,...");
    }
    if (!h[1].equals(FORMAT_VERSION)) {
      throw new FileRejection(
          RejectReason.UNSUPPORTED_FORMAT_VERSION, "unsupported format version " + h[1]);
    }
    UUID payoutFileId;
    try {
      payoutFileId = UUID.fromString(h[2]);
    } catch (RuntimeException e) {
      throw new FileRejection(RejectReason.MALFORMED_HEADER, "malformed payout file id");
    }
    LocalDate date = SettlementReportParser.date(h[3], RejectReason.MALFORMED_HEADER, "date");
    String currency = SettlementReportParser.currency(h[4], currencies);
    int scale = currencies.exponent(currency).orElseThrow();
    if (!REFERENCE.matcher(h[5]).matches()) {
      throw new FileRejection(RejectReason.MALFORMED_HEADER, "malformed bank reference");
    }
    if (!lines.get(1).equals(COLUMNS)) {
      throw new FileRejection(RejectReason.MALFORMED_COLUMNS, "unexpected column line");
    }
    LineErrors errors = new LineErrors();
    List<ParsedFile.StatusLine> parsed = new ArrayList<>();
    long paid = 0;
    long returned = 0;
    for (int i = 2; i < lines.size() - 1; i++) {
      int lineNo = i + 1;
      String[] d = FileText.fields(lines.get(i));
      if (d.length != 5 || !d[0].equals("D")) {
        errors.add(lineNo, "not a D line of 5 fields");
        continue;
      }
      try {
        UUID payoutId = UUID.fromString(d[1]);
        SettlementReportParser.require(
            d[2].equals("PAID") || d[2].equals("RETURNED"), "unknown status " + d[2]);
        long amount = amount(d[3], scale);
        Optional<String> reason = d[4].isEmpty() ? Optional.empty() : Optional.of(d[4]);
        SettlementReportParser.require(
            d[2].equals("RETURNED") == reason.isPresent(),
            "a return reason goes with RETURNED and only with it");
        SettlementReportParser.require(
            reason.map(REASONS::contains).orElse(true), "unknown return reason");
        parsed.add(new ParsedFile.StatusLine(lineNo, payoutId, d[2], amount, reason));
        if (d[2].equals("PAID")) {
          paid = Math.addExact(paid, amount);
        } else {
          returned = Math.addExact(returned, amount);
        }
      } catch (RuntimeException e) {
        errors.add(lineNo, SettlementReportParser.message(e));
      }
    }
    errors.throwIfAny();
    String[] t = FileText.fields(lines.getLast());
    if (t.length != 5 || !t[0].equals("T")) {
      throw new FileRejection(RejectReason.MALFORMED_TRAILER, "the trailer is not T,count,...");
    }
    long count;
    long paidTotal;
    long returnedTotal;
    try {
      count = SettlementReportParser.integer(t[1]);
      paidTotal = amount(t[2], scale);
      returnedTotal = amount(t[3], scale);
    } catch (RuntimeException e) {
      throw new FileRejection(RejectReason.MALFORMED_TRAILER, "malformed trailer number");
    }
    if (count != parsed.size()) {
      throw new FileRejection(
          RejectReason.TRAILER_COUNT_MISMATCH,
          "the trailer counts " + count + " lines; the file has " + parsed.size());
    }
    if (paidTotal != paid || returnedTotal != returned) {
      throw new FileRejection(
          RejectReason.TRAILER_TOTAL_MISMATCH, "the trailer totals differ from the lines");
    }
    String text = new String(content, StandardCharsets.US_ASCII);
    String body = text.substring(0, text.length() - lines.getLast().length() - 1);
    if (!SHA256.matcher(t[4]).matches() || !t[4].equals(sha256(body))) {
      throw new FileRejection(RejectReason.CHECKSUM_MISMATCH, "the body checksum does not match");
    }
    return new ParsedFile(
        FORMAT_VERSION,
        currency,
        date,
        h[5],
        Math.addExact(paid, returned),
        Optional.of(payoutFileId),
        OptionalLong.empty(),
        OptionalLong.empty(),
        parsed);
  }

  /** A decimal amount with exactly {@code scale} decimals, in minor units; never negative. */
  static long amount(String text, int scale) {
    Pattern exact =
        Pattern.compile(scale == 0 ? "^[0-9]{1,18}$" : "^[0-9]{1,18}\\.[0-9]{" + scale + "}$");
    SettlementReportParser.require(exact.matcher(text).matches(), "malformed amount " + text);
    return new BigDecimal(text).movePointRight(scale).longValueExact();
  }

  static String sha256(String text) {
    try {
      return HexFormat.of()
          .formatHex(
              MessageDigest.getInstance("SHA-256")
                  .digest(text.getBytes(StandardCharsets.US_ASCII)));
    } catch (NoSuchAlgorithmException e) {
      throw new IllegalStateException("SHA-256 is unavailable", e);
    }
  }
}
