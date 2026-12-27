package com.ledgerline.reconciliation.iso20022;

import com.ledgerline.reconciliation.domain.Currencies;
import com.ledgerline.reconciliation.domain.FileRejection;
import com.ledgerline.reconciliation.domain.FileText;
import com.ledgerline.reconciliation.domain.LineErrors;
import com.ledgerline.reconciliation.domain.ParsedFile;
import com.ledgerline.reconciliation.domain.RejectReason;
import com.ledgerline.reconciliation.domain.StatementReferences;
import java.io.ByteArrayInputStream;
import java.io.IOException;
import java.io.InputStream;
import java.math.BigDecimal;
import java.net.URL;
import java.time.LocalDate;
import java.util.ArrayDeque;
import java.util.ArrayList;
import java.util.Deque;
import java.util.List;
import java.util.Optional;
import java.util.OptionalInt;
import java.util.OptionalLong;
import java.util.regex.Pattern;
import javax.xml.XMLConstants;
import javax.xml.stream.XMLInputFactory;
import javax.xml.stream.XMLStreamConstants;
import javax.xml.stream.XMLStreamException;
import javax.xml.stream.XMLStreamReader;
import javax.xml.transform.stream.StreamSource;
import javax.xml.validation.Schema;
import javax.xml.validation.SchemaFactory;
import javax.xml.validation.Validator;
import org.xml.sax.ErrorHandler;
import org.xml.sax.SAXException;
import org.xml.sax.SAXParseException;

/**
 * Validates and parses an ISO 20022 bank-to-customer statement (camt.053.001.08) within the subset
 * described by Ledgerline's subset schema, into the same statement lines as the CSV format.
 *
 * <p>The document is read three times, all from memory and never from anywhere else: a streaming
 * scan with a hardened reader that rejects any document type declaration, nesting deeper than
 * {@link #MAX_DEPTH} and more than {@link FileText#MAX_LINES} entries; validation against the
 * subset schema with external access disabled; and a streaming pass that maps the statement.
 * Entries with status PDNG or INFO are not booked and are skipped; the opening balance plus the
 * booked entries must equal the closing balance. An entry's bank reference is its AcctSvcrRef, or
 * else its transaction's; its counterparty reference is the first unstructured remittance line, or
 * else the EndToEndId unless NOTPROVIDED, or else FEE for a charges entry (ACMT/MDOP/CHRG); its
 * description is AddtlNtryInf.
 */
public final class Camt053Parser {

  public static final String FORMAT_VERSION = "camt.053.001.08";
  public static final String NAMESPACE = "urn:iso:std:iso:20022:tech:xsd:camt.053.001.08";
  public static final String SCHEMA_RESOURCE = "/iso20022/ledgerline-camt.053.001.08-subset.xsd";
  public static final int MAX_DEPTH = 16;

  private static final Pattern REFERENCE = Pattern.compile("^[ -~]{1,64}$");
  private static final Pattern COUNTERPARTY = Pattern.compile("^[A-Za-z0-9._:-]{1,64}$");
  private static final Pattern NOT_DESCRIPTION = Pattern.compile("[^A-Za-z0-9 ._:/-]");
  private static final Schema SCHEMA = loadSchema();

  private Camt053Parser() {}

  /** Whether the content is XML rather than CSV: its first non-blank byte is {@code <}. */
  public static boolean looksLikeXml(byte[] content) {
    int i = 0;
    if (content.length >= 3
        && (content[0] & 0xff) == 0xef
        && (content[1] & 0xff) == 0xbb
        && (content[2] & 0xff) == 0xbf) {
      i = 3;
    }
    while (i < content.length && Character.isWhitespace(content[i])) {
      i++;
    }
    return i < content.length && content[i] == '<';
  }

  /** A reader that resolves nothing outside the document and supports no DTD. */
  public static XMLInputFactory hardenedInputFactory() {
    XMLInputFactory factory = XMLInputFactory.newDefaultFactory();
    factory.setProperty(XMLInputFactory.SUPPORT_DTD, false);
    factory.setProperty(XMLInputFactory.IS_SUPPORTING_EXTERNAL_ENTITIES, false);
    factory.setProperty(XMLInputFactory.IS_REPLACING_ENTITY_REFERENCES, true);
    factory.setProperty(XMLInputFactory.IS_COALESCING, true);
    factory.setProperty(XMLConstants.ACCESS_EXTERNAL_DTD, "");
    factory.setXMLResolver((publicId, systemId, baseUri, namespace) -> {
      throw new XMLStreamException("external resources are never resolved: " + systemId);
    });
    return factory;
  }

  /** A validator of the subset schema that accesses nothing outside the document. */
  public static Validator hardenedValidator() {
    Validator validator = SCHEMA.newValidator();
    try {
      validator.setFeature(XMLConstants.FEATURE_SECURE_PROCESSING, true);
      validator.setFeature("http://apache.org/xml/features/disallow-doctype-decl", true);
      validator.setProperty(XMLConstants.ACCESS_EXTERNAL_DTD, "");
      validator.setProperty(XMLConstants.ACCESS_EXTERNAL_SCHEMA, "");
    } catch (SAXException e) {
      throw new IllegalStateException("the schema validator cannot be hardened", e);
    }
    validator.setResourceResolver((type, namespace, publicId, systemId, baseUri) -> {
      throw new IllegalStateException("external resources are never resolved: " + systemId);
    });
    return validator;
  }

  private static Schema loadSchema() {
    URL url = Camt053Parser.class.getResource(SCHEMA_RESOURCE);
    if (url == null) {
      throw new IllegalStateException("missing " + SCHEMA_RESOURCE);
    }
    try (InputStream in = url.openStream()) {
      SchemaFactory factory = SchemaFactory.newDefaultInstance();
      factory.setFeature(XMLConstants.FEATURE_SECURE_PROCESSING, true);
      factory.setProperty(XMLConstants.ACCESS_EXTERNAL_DTD, "");
      factory.setProperty(XMLConstants.ACCESS_EXTERNAL_SCHEMA, "");
      return factory.newSchema(new StreamSource(in, url.toExternalForm()));
    } catch (IOException | SAXException e) {
      throw new IllegalStateException("cannot load " + SCHEMA_RESOURCE, e);
    }
  }

  public static ParsedFile parse(byte[] content, Currencies currencies) {
    if (content.length == 0) {
      throw new FileRejection(RejectReason.EMPTY_FILE, "the file is empty");
    }
    scan(content);
    validate(content);
    return map(content, currencies);
  }

  private static void scan(byte[] content) {
    XMLStreamReader reader = null;
    try {
      reader = hardenedInputFactory().createXMLStreamReader(new ByteArrayInputStream(content));
      String encoding = reader.getCharacterEncodingScheme();
      if (encoding != null && !encoding.equalsIgnoreCase("UTF-8")) {
        throw new FileRejection(
            RejectReason.XML_MALFORMED, "the document is not UTF-8 but " + encoding);
      }
      int depth = 0;
      int entries = 0;
      while (reader.hasNext()) {
        switch (reader.next()) {
          case XMLStreamConstants.DTD ->
              throw new FileRejection(
                  RejectReason.XML_DOCTYPE_FORBIDDEN,
                  "a document type declaration is not accepted");
          case XMLStreamConstants.ENTITY_REFERENCE ->
              throw new FileRejection(
                  RejectReason.XML_DOCTYPE_FORBIDDEN, "entity references are not accepted");
          case XMLStreamConstants.START_ELEMENT -> {
            depth++;
            if (depth > MAX_DEPTH) {
              throw new FileRejection(
                  RejectReason.XML_TOO_DEEP, "elements are nested deeper than " + MAX_DEPTH);
            }
            if ("Ntry".equals(reader.getLocalName()) && ++entries > FileText.MAX_LINES) {
              throw new FileRejection(
                  RejectReason.TOO_MANY_LINES,
                  "the statement has more than " + FileText.MAX_LINES + " entries");
            }
          }
          case XMLStreamConstants.END_ELEMENT -> depth--;
          default -> {}
        }
      }
    } catch (XMLStreamException e) {
      throw new FileRejection(RejectReason.XML_MALFORMED, "not well-formed XML: " + text(e));
    } finally {
      close(reader);
    }
  }

  private static void validate(byte[] content) {
    Validator validator = hardenedValidator();
    validator.setErrorHandler(
        new ErrorHandler() {
          @Override
          public void warning(SAXParseException e) {}

          @Override
          public void error(SAXParseException e) throws SAXException {
            throw e;
          }

          @Override
          public void fatalError(SAXParseException e) throws SAXException {
            throw e;
          }
        });
    try {
      validator.validate(new StreamSource(new ByteArrayInputStream(content)));
    } catch (SAXParseException e) {
      throw new FileRejection(
          RejectReason.SCHEMA_INVALID,
          "line %d: %s".formatted(e.getLineNumber(), String.valueOf(e.getMessage())));
    } catch (SAXException | IOException | RuntimeException e) {
      throw new FileRejection(RejectReason.SCHEMA_INVALID, String.valueOf(e.getMessage()));
    }
  }

  private record Balance(String type, long amountMinor, LocalDate date) {}

  /** The fields of one entry, collected as its elements are read. */
  private static final class Entry {
    String amount;
    String currency;
    String direction;
    String status;
    String bookingDate;
    String valueDate;
    String reference;
    String transactionReference;
    String endToEndId;
    String remittance;
    String domain;
    String family;
    String subFamily;
    String information;
  }

  private static ParsedFile map(byte[] content, Currencies currencies) {
    XMLStreamReader reader = null;
    Deque<String> path = new ArrayDeque<>();
    String accountId = null;
    String currency = null;
    List<Balance> balances = new ArrayList<>();
    String balanceType = null;
    String balanceAmount = null;
    String balanceCurrency = null;
    String balanceDirection = null;
    String balanceDate = null;
    List<Entry> entries = new ArrayList<>();
    Entry entry = null;
    try {
      reader = hardenedInputFactory().createXMLStreamReader(new ByteArrayInputStream(content));
      while (reader.hasNext()) {
        int event = reader.next();
        if (event == XMLStreamConstants.START_ELEMENT) {
          String name = reader.getLocalName();
          path.addLast(name);
          String at = String.join("/", path);
          switch (at) {
            case "Document/BkToCstmrStmt/Stmt/Bal" -> {
              balanceType = null;
              balanceAmount = null;
              balanceCurrency = null;
              balanceDirection = null;
              balanceDate = null;
            }
            case "Document/BkToCstmrStmt/Stmt/Ntry" -> entry = new Entry();
            case "Document/BkToCstmrStmt/Stmt/Bal/Amt" ->
                balanceCurrency = reader.getAttributeValue(null, "Ccy");
            case "Document/BkToCstmrStmt/Stmt/Ntry/Amt" ->
                entry.currency = reader.getAttributeValue(null, "Ccy");
            default -> {}
          }
          if (reader.hasNext() && isLeaf(at)) {
            String text = reader.getElementText().strip();
            path.removeLast();
            switch (at) {
              case "Document/BkToCstmrStmt/Stmt/Acct/Id/IBAN",
                  "Document/BkToCstmrStmt/Stmt/Acct/Id/Othr/Id" ->
                  accountId = text;
              case "Document/BkToCstmrStmt/Stmt/Acct/Ccy" -> currency = text;
              case "Document/BkToCstmrStmt/Stmt/Bal/Tp/CdOrPrtry/Cd" -> balanceType = text;
              case "Document/BkToCstmrStmt/Stmt/Bal/Amt" -> balanceAmount = text;
              case "Document/BkToCstmrStmt/Stmt/Bal/CdtDbtInd" -> balanceDirection = text;
              case "Document/BkToCstmrStmt/Stmt/Bal/Dt/Dt" -> balanceDate = text;
              case "Document/BkToCstmrStmt/Stmt/Ntry/Amt" -> entry.amount = text;
              case "Document/BkToCstmrStmt/Stmt/Ntry/CdtDbtInd" -> entry.direction = text;
              case "Document/BkToCstmrStmt/Stmt/Ntry/Sts/Cd" -> entry.status = text;
              case "Document/BkToCstmrStmt/Stmt/Ntry/BookgDt/Dt" -> entry.bookingDate = text;
              case "Document/BkToCstmrStmt/Stmt/Ntry/ValDt/Dt" -> entry.valueDate = text;
              case "Document/BkToCstmrStmt/Stmt/Ntry/AcctSvcrRef" -> entry.reference = text;
              case "Document/BkToCstmrStmt/Stmt/Ntry/BkTxCd/Domn/Cd" -> entry.domain = text;
              case "Document/BkToCstmrStmt/Stmt/Ntry/BkTxCd/Domn/Fmly/Cd" -> entry.family = text;
              case "Document/BkToCstmrStmt/Stmt/Ntry/BkTxCd/Domn/Fmly/SubFmlyCd" ->
                  entry.subFamily = text;
              case "Document/BkToCstmrStmt/Stmt/Ntry/NtryDtls/TxDtls/Refs/AcctSvcrRef" ->
                  entry.transactionReference = text;
              case "Document/BkToCstmrStmt/Stmt/Ntry/NtryDtls/TxDtls/Refs/EndToEndId" ->
                  entry.endToEndId = text;
              case "Document/BkToCstmrStmt/Stmt/Ntry/NtryDtls/TxDtls/RmtInf/Ustrd" -> {
                if (entry.remittance == null) {
                  entry.remittance = text;
                }
              }
              case "Document/BkToCstmrStmt/Stmt/Ntry/AddtlNtryInf" -> entry.information = text;
              default -> {}
            }
          }
        } else if (event == XMLStreamConstants.END_ELEMENT) {
          String at = String.join("/", path);
          if (at.equals("Document/BkToCstmrStmt/Stmt/Bal")) {
            balances.add(
                balance(
                    balanceType,
                    balanceAmount,
                    balanceCurrency,
                    balanceDirection,
                    balanceDate,
                    currency,
                    currencies));
          } else if (at.equals("Document/BkToCstmrStmt/Stmt/Ntry")) {
            entries.add(entry);
            entry = null;
          }
          path.removeLast();
        }
      }
    } catch (XMLStreamException e) {
      throw new FileRejection(RejectReason.XML_MALFORMED, "not well-formed XML: " + text(e));
    } finally {
      close(reader);
    }
    return statement(accountId, currency, balances, entries, currencies);
  }

  private static boolean isLeaf(String at) {
    return switch (at) {
      case "Document/BkToCstmrStmt/Stmt/Acct/Id/IBAN",
          "Document/BkToCstmrStmt/Stmt/Acct/Id/Othr/Id",
          "Document/BkToCstmrStmt/Stmt/Acct/Ccy",
          "Document/BkToCstmrStmt/Stmt/Bal/Tp/CdOrPrtry/Cd",
          "Document/BkToCstmrStmt/Stmt/Bal/Amt",
          "Document/BkToCstmrStmt/Stmt/Bal/CdtDbtInd",
          "Document/BkToCstmrStmt/Stmt/Bal/Dt/Dt",
          "Document/BkToCstmrStmt/Stmt/Ntry/Amt",
          "Document/BkToCstmrStmt/Stmt/Ntry/CdtDbtInd",
          "Document/BkToCstmrStmt/Stmt/Ntry/Sts/Cd",
          "Document/BkToCstmrStmt/Stmt/Ntry/BookgDt/Dt",
          "Document/BkToCstmrStmt/Stmt/Ntry/ValDt/Dt",
          "Document/BkToCstmrStmt/Stmt/Ntry/AcctSvcrRef",
          "Document/BkToCstmrStmt/Stmt/Ntry/BkTxCd/Domn/Cd",
          "Document/BkToCstmrStmt/Stmt/Ntry/BkTxCd/Domn/Fmly/Cd",
          "Document/BkToCstmrStmt/Stmt/Ntry/BkTxCd/Domn/Fmly/SubFmlyCd",
          "Document/BkToCstmrStmt/Stmt/Ntry/NtryDtls/TxDtls/Refs/AcctSvcrRef",
          "Document/BkToCstmrStmt/Stmt/Ntry/NtryDtls/TxDtls/Refs/EndToEndId",
          "Document/BkToCstmrStmt/Stmt/Ntry/NtryDtls/TxDtls/RmtInf/Ustrd",
          "Document/BkToCstmrStmt/Stmt/Ntry/AddtlNtryInf" ->
          true;
      default -> false;
    };
  }

  private static Balance balance(
      String type,
      String amount,
      String amountCurrency,
      String direction,
      String date,
      String currency,
      Currencies currencies) {
    if (currency == null || !currency.equals(amountCurrency)) {
      throw new FileRejection(
          RejectReason.MALFORMED_BALANCES,
          "the %s balance is in %s, not the account currency %s"
              .formatted(type, amountCurrency, currency));
    }
    int exponent = exponent(currency, currencies);
    try {
      long minor = minor(amount, exponent);
      return new Balance(type, "DBIT".equals(direction) ? -minor : minor, LocalDate.parse(date));
    } catch (RuntimeException e) {
      throw new FileRejection(
          RejectReason.MALFORMED_BALANCES, "the %s balance: %s".formatted(type, message(e)));
    }
  }

  private static int exponent(String currency, Currencies currencies) {
    OptionalInt exponent = currencies.exponent(currency);
    if (exponent.isEmpty()) {
      throw new FileRejection(RejectReason.UNKNOWN_CURRENCY, "unsupported currency " + currency);
    }
    return exponent.getAsInt();
  }

  /** An exact decimal amount in minor units; more precision than the currency has is an error. */
  static long minor(String amount, int exponent) {
    BigDecimal value = new BigDecimal(amount);
    BigDecimal scaled = value.movePointRight(exponent);
    if (scaled.stripTrailingZeros().scale() > 0) {
      throw new IllegalArgumentException(
          "amount " + amount + " has more decimal places than the currency's " + exponent);
    }
    return scaled.longValueExact();
  }

  private static ParsedFile statement(
      String accountId,
      String currency,
      List<Balance> balances,
      List<Entry> entries,
      Currencies currencies) {
    int exponent = exponent(currency, currencies);
    if (accountId == null || !REFERENCE.matcher(accountId).matches()) {
      throw new FileRejection(RejectReason.MALFORMED_HEADER, "malformed account identification");
    }
    Balance opening = only(balances, "OPBD");
    Balance closing = only(balances, "CLBD");
    LineErrors errors = new LineErrors();
    List<ParsedFile.StatementLine> lines = new ArrayList<>();
    long credits = 0;
    long debits = 0;
    for (int i = 0; i < entries.size(); i++) {
      Entry e = entries.get(i);
      int lineNo = i + 1;
      if (!"BOOK".equals(e.status)) {
        continue;
      }
      try {
        require(currency.equals(e.currency), "the entry is in " + e.currency + ", not " + currency);
        long amount = minor(e.amount, exponent);
        require(amount != 0, "an entry moves a non-zero amount");
        long signed = "DBIT".equals(e.direction) ? -amount : amount;
        String date = e.valueDate != null ? e.valueDate : e.bookingDate;
        require(date != null, "an entry has a value or booking date");
        String reference = e.reference != null ? e.reference : e.transactionReference;
        require(
            reference != null && REFERENCE.matcher(reference).matches(),
            "an entry has an account servicer reference of printable ASCII");
        lines.add(
            new ParsedFile.StatementLine(
                lineNo,
                LocalDate.parse(date),
                reference,
                description(e.information),
                signed,
                counterparty(e)));
        if (signed > 0) {
          credits = Math.addExact(credits, signed);
        } else {
          debits = Math.addExact(debits, -signed);
        }
      } catch (RuntimeException ex) {
        errors.add(lineNo, message(ex));
      }
    }
    errors.throwIfAny();
    long expected = Math.subtractExact(Math.addExact(opening.amountMinor(), credits), debits);
    if (expected != closing.amountMinor()) {
      throw new FileRejection(
          RejectReason.STATEMENT_UNBALANCED,
          "opening %d plus booked entries %d is %d, not the closing balance %d"
              .formatted(opening.amountMinor(), credits - debits, expected, closing.amountMinor()));
    }
    return new ParsedFile(
        FORMAT_VERSION,
        currency,
        closing.date(),
        accountId,
        Math.subtractExact(credits, debits),
        Optional.empty(),
        OptionalLong.of(opening.amountMinor()),
        OptionalLong.of(closing.amountMinor()),
        lines);
  }

  private static Balance only(List<Balance> balances, String type) {
    List<Balance> found = balances.stream().filter(b -> b.type().equals(type)).toList();
    if (found.size() != 1) {
      throw new FileRejection(
          RejectReason.MALFORMED_BALANCES,
          "a statement has exactly one %s balance, not %d".formatted(type, found.size()));
    }
    return found.getFirst();
  }

  private static String counterparty(Entry e) {
    String candidate;
    if (e.remittance != null) {
      candidate = e.remittance;
    } else if (e.endToEndId != null && !e.endToEndId.equals("NOTPROVIDED")) {
      candidate = e.endToEndId;
    } else if ("ACMT".equals(e.domain) && "MDOP".equals(e.family) && "CHRG".equals(e.subFamily)) {
      candidate = StatementReferences.FEE;
    } else {
      return "";
    }
    return COUNTERPARTY.matcher(candidate).matches() ? candidate : "";
  }

  private static String description(String information) {
    if (information == null) {
      return "";
    }
    String clean = NOT_DESCRIPTION.matcher(information).replaceAll(" ").strip();
    return clean.length() > 140 ? clean.substring(0, 140).strip() : clean;
  }

  private static String text(XMLStreamException e) {
    String message = String.valueOf(e.getMessage());
    return message.length() > 300 ? message.substring(0, 300) : message;
  }

  private static void require(boolean condition, String problem) {
    if (!condition) {
      throw new IllegalArgumentException(problem);
    }
  }

  private static String message(RuntimeException e) {
    return e instanceof IllegalArgumentException && e.getMessage() != null
        ? e.getMessage()
        : "malformed field (" + e.getClass().getSimpleName() + ")";
  }

  private static void close(XMLStreamReader reader) {
    if (reader != null) {
      try {
        reader.close();
      } catch (XMLStreamException ignored) {
        // closing an in-memory reader releases nothing that can fail
      }
    }
  }
}
