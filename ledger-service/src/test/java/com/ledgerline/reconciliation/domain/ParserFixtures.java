package com.ledgerline.reconciliation.domain;

import java.nio.charset.StandardCharsets;
import java.util.List;
import java.util.OptionalInt;

final class ParserFixtures {

  static final Currencies CURRENCIES =
      code ->
          switch (code) {
            case "USD", "EUR" -> OptionalInt.of(2);
            case "JPY" -> OptionalInt.of(0);
            default -> OptionalInt.empty();
          };

  private ParserFixtures() {}

  static byte[] bytes(String text) {
    return text.getBytes(StandardCharsets.US_ASCII);
  }

  static String statement(long opening, List<String> lines) {
    StringBuilder s = new StringBuilder("H,LLBANKSTMT-1,ACC-1,2026-12-28,USD,");
    s.append(opening).append('\n').append(BankStatementParser.COLUMNS).append('\n');
    long credits = 0;
    long debits = 0;
    for (String line : lines) {
      s.append("D,").append(line).append('\n');
      long amount = Long.parseLong(line.split(",", -1)[3]);
      if (amount > 0) {
        credits += amount;
      } else {
        debits -= amount;
      }
    }
    return s.append("T,")
        .append(lines.size())
        .append(',')
        .append(credits)
        .append(',')
        .append(debits)
        .append(',')
        .append(opening + credits - debits)
        .append('\n')
        .toString();
  }

  static String report(List<String> rows) {
    StringBuilder s = new StringBuilder("H,1,2026-12-28,USD,SIM-A-20261228\n");
    s.append(SettlementReportParser.COLUMNS).append('\n');
    long gross = 0;
    long fee = 0;
    for (String row : rows) {
      s.append("D,").append(row).append('\n');
      String[] f = row.split(",", -1);
      gross += Long.parseLong(f[6]);
      fee += Long.parseLong(f[7]);
    }
    return s.append("T,")
        .append(rows.size())
        .append(',')
        .append(gross)
        .append(',')
        .append(fee)
        .append(',')
        .append(gross - fee)
        .append('\n')
        .toString();
  }

  static String reportRow(String key, String operation, long gross, long fee) {
    return "2026-12-28,SIM-A-20261228,ref-"
        + key
        + ","
        + key
        + ",auth-1,"
        + operation
        + ","
        + gross
        + ","
        + fee
        + ","
        + (gross - fee)
        + ",USD,2026-12-25T10:00:00Z";
  }

  static String status(String payoutFileId, List<String> lines, String paid, String returned) {
    StringBuilder body = new StringBuilder("H,LLPAYOUTSTATUS-1,");
    body.append(payoutFileId).append(",2026-12-28,USD,BANK-1\n");
    body.append(PayoutStatusParser.COLUMNS).append('\n');
    for (String line : lines) {
      body.append("D,").append(line).append('\n');
    }
    String text = body.toString();
    return text
        + "T,"
        + lines.size()
        + ","
        + paid
        + ","
        + returned
        + ","
        + PayoutStatusParser.sha256(text)
        + "\n";
  }
}
