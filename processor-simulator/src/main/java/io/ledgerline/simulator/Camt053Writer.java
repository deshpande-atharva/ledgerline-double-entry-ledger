package io.ledgerline.simulator;

import java.math.BigDecimal;
import java.time.LocalDate;
import java.time.format.DateTimeFormatter;
import java.util.Currency;
import java.util.List;

/**
 * Writes a statement as an ISO 20022 bank-to-customer statement (camt.053.001.08) within the subset
 * Ledgerline ingests. Each line becomes one booked entry carrying the same value date, bank
 * reference (AcctSvcrRef), description (AddtlNtryInf), signed amount and counterparty reference as
 * the CSV line: a bank fee is a charges entry (ACMT/MDOP/CHRG) without remittance information, any
 * other reference is the entry's single unstructured remittance line, and an empty reference writes
 * none. The output depends only on the statement, so the same statement always gives the same
 * bytes.
 */
public final class Camt053Writer {

  public static final String NAMESPACE = "urn:iso:std:iso:20022:tech:xsd:camt.053.001.08";
  private static final DateTimeFormatter DAY = DateTimeFormatter.BASIC_ISO_DATE;

  /** One booked entry: credits to the account positive. */
  public record Entry(
      LocalDate valueDate, String bankReference, String description, long amount, String party) {}

  private Camt053Writer() {}

  public static String write(
      String account,
      String currency,
      LocalDate date,
      long openingMinor,
      long closingMinor,
      List<Entry> entries) {
    int exponent = Currency.getInstance(currency).getDefaultFractionDigits();
    String created = date + "T23:59:59Z";
    StringBuilder x = new StringBuilder(512 + entries.size() * 512);
    x.append("<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n");
    x.append("<Document xmlns=\"").append(NAMESPACE).append("\">\n");
    x.append("  <BkToCstmrStmt>\n");
    x.append("    <GrpHdr>\n");
    element(x, 6, "MsgId", bounded("MSG-" + account + "-" + DAY.format(date), 35));
    element(x, 6, "CreDtTm", created);
    x.append("    </GrpHdr>\n");
    x.append("    <Stmt>\n");
    element(x, 6, "Id", bounded("STMT-" + account + "-" + DAY.format(date), 35));
    element(x, 6, "CreDtTm", created);
    x.append("      <Acct>\n        <Id>\n          <Othr>\n");
    element(x, 12, "Id", account);
    x.append("          </Othr>\n        </Id>\n");
    element(x, 8, "Ccy", currency);
    x.append("      </Acct>\n");
    balance(x, "OPBD", openingMinor, currency, exponent, date);
    balance(x, "CLBD", closingMinor, currency, exponent, date);
    for (Entry e : entries) {
      x.append("      <Ntry>\n");
      amount(x, 8, Math.abs(e.amount()), currency, exponent);
      element(x, 8, "CdtDbtInd", e.amount() > 0 ? "CRDT" : "DBIT");
      x.append("        <Sts>\n");
      element(x, 10, "Cd", "BOOK");
      x.append("        </Sts>\n");
      x.append("        <BookgDt>\n");
      element(x, 10, "Dt", date.toString());
      x.append("        </BookgDt>\n");
      x.append("        <ValDt>\n");
      element(x, 10, "Dt", e.valueDate().toString());
      x.append("        </ValDt>\n");
      element(x, 8, "AcctSvcrRef", e.bankReference());
      boolean fee = "FEE".equals(e.party());
      x.append("        <BkTxCd>\n          <Domn>\n");
      element(x, 12, "Cd", fee ? "ACMT" : "PMNT");
      x.append("            <Fmly>\n");
      element(x, 14, "Cd", fee ? "MDOP" : e.amount() > 0 ? "RCDT" : "ICDT");
      element(x, 14, "SubFmlyCd", fee ? "CHRG" : "ESCT");
      x.append("            </Fmly>\n          </Domn>\n        </BkTxCd>\n");
      if (!fee && !e.party().isEmpty()) {
        x.append("        <NtryDtls>\n          <TxDtls>\n            <RmtInf>\n");
        element(x, 14, "Ustrd", e.party());
        x.append("            </RmtInf>\n          </TxDtls>\n        </NtryDtls>\n");
      }
      if (!e.description().isEmpty()) {
        element(x, 8, "AddtlNtryInf", e.description());
      }
      x.append("      </Ntry>\n");
    }
    x.append("    </Stmt>\n");
    x.append("  </BkToCstmrStmt>\n");
    x.append("</Document>\n");
    return x.toString();
  }

  private static void balance(
      StringBuilder x, String type, long minor, String currency, int exponent, LocalDate date) {
    x.append("      <Bal>\n        <Tp>\n          <CdOrPrtry>\n");
    element(x, 12, "Cd", type);
    x.append("          </CdOrPrtry>\n        </Tp>\n");
    amount(x, 8, Math.abs(minor), currency, exponent);
    element(x, 8, "CdtDbtInd", minor < 0 ? "DBIT" : "CRDT");
    x.append("        <Dt>\n");
    element(x, 10, "Dt", date.toString());
    x.append("        </Dt>\n");
    x.append("      </Bal>\n");
  }

  private static void amount(StringBuilder x, int indent, long minor, String currency, int exp) {
    x.append(" ".repeat(indent))
        .append("<Amt Ccy=\"")
        .append(currency)
        .append("\">")
        .append(BigDecimal.valueOf(minor, exp).toPlainString())
        .append("</Amt>\n");
  }

  private static void element(StringBuilder x, int indent, String name, String text) {
    x.append(" ".repeat(indent))
        .append('<')
        .append(name)
        .append('>')
        .append(escape(text))
        .append("</")
        .append(name)
        .append(">\n");
  }

  private static String bounded(String text, int max) {
    return text.length() > max ? text.substring(0, max) : text;
  }

  static String escape(String text) {
    StringBuilder out = new StringBuilder(text.length());
    for (char c : text.toCharArray()) {
      switch (c) {
        case '&' -> out.append("&amp;");
        case '<' -> out.append("&lt;");
        case '>' -> out.append("&gt;");
        case '"' -> out.append("&quot;");
        case '\'' -> out.append("&apos;");
        default -> out.append(c);
      }
    }
    return out.toString();
  }
}
