package com.ledgerline.reconciliation.domain;

import java.time.LocalDate;
import java.util.ArrayList;
import java.util.HashSet;
import java.util.List;
import java.util.Optional;
import java.util.OptionalLong;
import java.util.Set;
import java.util.regex.Pattern;

/**
 * Validates and parses a bank statement ({@code LLBANKSTMT-1}): a header {@code
 * H,version,account,date,currency,openingMinor}, a fixed column line, {@code
 * D,valueDate,bankReference,description,amountMinor,counterpartyReference} lines and a trailer
 * {@code T,count,creditsMinor,debitsMinor,closingMinor}. Amounts are signed integer minor units,
 * credits to the account positive. The opening balance plus the lines must equal the closing
 * balance, and the trailer's credits and debits must equal the lines'. A repeated bank reference is
 * not a parse error: it is reconciled as a duplicate line.
 */
public final class BankStatementParser {

  public static final String FORMAT_VERSION = "LLBANKSTMT-1";
  public static final String COLUMNS =
      "record_type,value_date,bank_reference,description,amount_minor,counterparty_reference";

  private static final Pattern ACCOUNT = Pattern.compile("^[A-Za-z0-9._-]{1,64}$");
  private static final Pattern REFERENCE = Pattern.compile("^[A-Za-z0-9._:-]{1,64}$");
  private static final Pattern COUNTERPARTY = Pattern.compile("^[A-Za-z0-9._:-]{0,64}$");
  private static final Pattern DESCRIPTION = Pattern.compile("^[A-Za-z0-9 ._:/-]{0,140}$");

  private BankStatementParser() {}

  public static ParsedFile parse(byte[] content, Currencies currencies) {
    List<String> lines = FileText.lines(content);
    if (lines.size() < 3) {
      throw new FileRejection(
          RejectReason.MALFORMED_TRAILER, "a statement has a header, a column line and a trailer");
    }
    String[] h = FileText.fields(lines.getFirst());
    if (h.length != 6 || !h[0].equals("H")) {
      throw new FileRejection(RejectReason.MALFORMED_HEADER, "the header is not H,version,...");
    }
    if (!h[1].equals(FORMAT_VERSION)) {
      throw new FileRejection(
          RejectReason.UNSUPPORTED_FORMAT_VERSION, "unsupported format version " + h[1]);
    }
    if (!ACCOUNT.matcher(h[2]).matches()) {
      throw new FileRejection(RejectReason.MALFORMED_HEADER, "malformed account");
    }
    LocalDate date = SettlementReportParser.date(h[3], RejectReason.MALFORMED_HEADER, "date");
    String currency = SettlementReportParser.currency(h[4], currencies);
    long opening;
    try {
      opening = SettlementReportParser.integer(h[5]);
    } catch (RuntimeException e) {
      throw new FileRejection(RejectReason.MALFORMED_HEADER, "malformed opening balance");
    }
    if (!lines.get(1).equals(COLUMNS)) {
      throw new FileRejection(RejectReason.MALFORMED_COLUMNS, "unexpected column line");
    }
    LineErrors errors = new LineErrors();
    List<ParsedFile.StatementLine> parsed = new ArrayList<>();
    long credits = 0;
    long debits = 0;
    for (int i = 2; i < lines.size() - 1; i++) {
      int lineNo = i + 1;
      String[] d = FileText.fields(lines.get(i));
      if (d.length != 6 || !d[0].equals("D")) {
        errors.add(lineNo, "not a D line of 6 fields");
        continue;
      }
      try {
        LocalDate valueDate = LocalDate.parse(d[1]);
        SettlementReportParser.require(REFERENCE.matcher(d[2]).matches(), "malformed reference");
        SettlementReportParser.require(
            DESCRIPTION.matcher(d[3]).matches(), "malformed description");
        long amount = SettlementReportParser.integer(d[4]);
        SettlementReportParser.require(amount != 0, "a line moves a non-zero amount");
        SettlementReportParser.require(
            COUNTERPARTY.matcher(d[5]).matches(), "malformed counterparty reference");
        parsed.add(new ParsedFile.StatementLine(lineNo, valueDate, d[2], d[3], amount, d[5]));
        if (amount > 0) {
          credits = Math.addExact(credits, amount);
        } else {
          debits = Math.addExact(debits, -amount);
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
    long[] totals = SettlementReportParser.trailerNumbers(t);
    if (totals[0] != parsed.size()) {
      throw new FileRejection(
          RejectReason.TRAILER_COUNT_MISMATCH,
          "the trailer counts " + totals[0] + " lines; the file has " + parsed.size());
    }
    if (totals[1] != credits || totals[2] != debits) {
      throw new FileRejection(
          RejectReason.TRAILER_TOTAL_MISMATCH,
          "the trailer credits and debits %d,%d differ from the lines %d,%d"
              .formatted(totals[1], totals[2], credits, debits));
    }
    long closing = Math.subtractExact(Math.addExact(opening, credits), debits);
    if (totals[3] != closing) {
      throw new FileRejection(
          RejectReason.STATEMENT_UNBALANCED,
          "opening %d plus lines %d is %d, not the closing balance %d"
              .formatted(opening, credits - debits, closing, totals[3]));
    }
    return new ParsedFile(
        FORMAT_VERSION,
        currency,
        date,
        h[2],
        Math.subtractExact(credits, debits),
        Optional.empty(),
        OptionalLong.of(opening),
        OptionalLong.of(closing),
        parsed);
  }

  /** The bank references that occur more than once in the lines. */
  public static Set<String> repeatedReferences(List<ParsedFile.StatementLine> lines) {
    Set<String> seen = new HashSet<>();
    Set<String> repeated = new HashSet<>();
    for (ParsedFile.StatementLine line : lines) {
      if (!seen.add(line.bankReference())) {
        repeated.add(line.bankReference());
      }
    }
    return repeated;
  }
}
