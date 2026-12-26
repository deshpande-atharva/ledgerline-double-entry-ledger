package com.ledgerline.reconciliation.domain;

import java.time.Instant;
import java.time.LocalDate;
import java.util.ArrayList;
import java.util.List;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.Set;
import java.util.regex.Pattern;

/**
 * Validates and parses a processor settlement report (format version 1): a header {@code
 * H,1,settlementDate,currency,batchReference}, a fixed column line, {@code D} rows and a trailer
 * {@code T,count,gross,fee,net}. Amounts are signed integer minor units and {@code net = gross -
 * fee} on every row. A row's currency may differ from the header's; that is a reconciliation
 * finding, not a parse error.
 */
public final class SettlementReportParser {

  public static final String FORMAT_VERSION = "1";
  public static final String COLUMNS =
      "record_type,settlement_date,batch_reference,processor_reference,merchant_reference,"
          + "authorization_reference,operation,gross_minor,fee_minor,net_minor,currency,captured_at";

  private static final Pattern CURRENCY = Pattern.compile("^[A-Z]{3}$");
  private static final Pattern TEXT = Pattern.compile("^[A-Za-z0-9._:-]{1,128}$");
  private static final Pattern KEY = Pattern.compile("^[A-Za-z0-9._:-]{1,255}$");
  private static final Pattern INTEGER = Pattern.compile("^-?[0-9]{1,18}$");
  private static final Set<String> OPERATIONS = Set.of("CAPTURE", "REFUND");

  private SettlementReportParser() {}

  public static ParsedFile parse(byte[] content, Currencies currencies) {
    List<String> lines = FileText.lines(content);
    if (lines.size() < 3) {
      throw new FileRejection(
          RejectReason.MALFORMED_TRAILER, "a report has a header, a column line and a trailer");
    }
    String[] h = FileText.fields(lines.getFirst());
    if (h.length != 5 || !h[0].equals("H")) {
      throw new FileRejection(RejectReason.MALFORMED_HEADER, "the header is not H,version,...");
    }
    if (!h[1].equals(FORMAT_VERSION)) {
      throw new FileRejection(
          RejectReason.UNSUPPORTED_FORMAT_VERSION, "unsupported format version " + h[1]);
    }
    LocalDate date = date(h[2], RejectReason.MALFORMED_HEADER, "settlement date");
    String currency = currency(h[3], currencies);
    if (!TEXT.matcher(h[4]).matches()) {
      throw new FileRejection(RejectReason.MALFORMED_HEADER, "malformed batch reference");
    }
    if (!lines.get(1).equals(COLUMNS)) {
      throw new FileRejection(RejectReason.MALFORMED_COLUMNS, "unexpected column line");
    }
    LineErrors errors = new LineErrors();
    List<ParsedFile.ReportLine> rows = new ArrayList<>();
    long gross = 0;
    long fee = 0;
    for (int i = 2; i < lines.size() - 1; i++) {
      int lineNo = i + 1;
      String[] d = FileText.fields(lines.get(i));
      if (d.length != 12 || !d[0].equals("D")) {
        errors.add(lineNo, "not a D row of 12 fields");
        continue;
      }
      try {
        LocalDate settlementDate = LocalDate.parse(d[1]);
        require(TEXT.matcher(d[2]).matches(), "malformed batch reference");
        require(TEXT.matcher(d[3]).matches(), "malformed processor reference");
        require(KEY.matcher(d[4]).matches(), "malformed merchant reference");
        require(TEXT.matcher(d[5]).matches(), "malformed authorization reference");
        require(OPERATIONS.contains(d[6]), "unknown operation " + d[6]);
        long g = integer(d[7]);
        long f = integer(d[8]);
        long n = integer(d[9]);
        require(n == Math.subtractExact(g, f), "net is not gross minus fee");
        require(d[6].equals("CAPTURE") ? g > 0 : g < 0, "gross has the wrong sign");
        require(f >= 0, "negative fee");
        require(CURRENCY.matcher(d[10]).matches(), "malformed currency");
        Instant capturedAt = Instant.parse(d[11]);
        rows.add(
            new ParsedFile.ReportLine(
                lineNo, settlementDate, d[2], d[3], d[4], d[5], d[6], g, f, n, d[10], capturedAt));
        gross = Math.addExact(gross, g);
        fee = Math.addExact(fee, f);
      } catch (RuntimeException e) {
        errors.add(lineNo, message(e));
      }
    }
    errors.throwIfAny();
    String[] t = FileText.fields(lines.getLast());
    if (t.length != 5 || !t[0].equals("T")) {
      throw new FileRejection(RejectReason.MALFORMED_TRAILER, "the trailer is not T,count,...");
    }
    long[] totals = trailerNumbers(t);
    if (totals[0] != rows.size()) {
      throw new FileRejection(
          RejectReason.TRAILER_COUNT_MISMATCH,
          "the trailer counts " + totals[0] + " rows; the file has " + rows.size());
    }
    long net = Math.subtractExact(gross, fee);
    if (totals[1] != gross || totals[2] != fee || totals[3] != net) {
      throw new FileRejection(
          RejectReason.TRAILER_TOTAL_MISMATCH,
          "the trailer totals %d,%d,%d differ from the rows %d,%d,%d"
              .formatted(totals[1], totals[2], totals[3], gross, fee, net));
    }
    return new ParsedFile(
        FORMAT_VERSION,
        currency,
        date,
        h[4],
        net,
        Optional.empty(),
        OptionalLong.empty(),
        OptionalLong.empty(),
        rows);
  }

  static long[] trailerNumbers(String[] t) {
    long[] values = new long[t.length - 1];
    for (int i = 1; i < t.length; i++) {
      if (!INTEGER.matcher(t[i]).matches()) {
        throw new FileRejection(RejectReason.MALFORMED_TRAILER, "malformed trailer number");
      }
      values[i - 1] = Long.parseLong(t[i]);
    }
    return values;
  }

  static String currency(String code, Currencies currencies) {
    if (!CURRENCY.matcher(code).matches() || currencies.exponent(code).isEmpty()) {
      throw new FileRejection(RejectReason.UNKNOWN_CURRENCY, "unsupported currency " + code);
    }
    return code;
  }

  static LocalDate date(String text, RejectReason reason, String what) {
    try {
      return LocalDate.parse(text);
    } catch (RuntimeException e) {
      throw new FileRejection(reason, "malformed " + what);
    }
  }

  static long integer(String text) {
    require(INTEGER.matcher(text).matches(), "malformed integer");
    return Long.parseLong(text);
  }

  static void require(boolean condition, String problem) {
    if (!condition) {
      throw new IllegalArgumentException(problem);
    }
  }

  static String message(RuntimeException e) {
    return e instanceof IllegalArgumentException && e.getMessage() != null
        ? e.getMessage()
        : "malformed field (" + e.getClass().getSimpleName() + ")";
  }
}
