package com.ledgerline.reconciliation.iso20022;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.reconciliation.domain.Currencies;
import com.ledgerline.reconciliation.domain.FileRejection;
import com.ledgerline.reconciliation.domain.ParsedFile;
import com.ledgerline.reconciliation.domain.RejectReason;
import com.sun.net.httpserver.HttpServer;
import java.io.IOException;
import java.net.InetAddress;
import java.net.InetSocketAddress;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.time.LocalDate;
import java.util.List;
import java.util.Map;
import java.util.OptionalInt;
import java.util.concurrent.atomic.AtomicInteger;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.io.TempDir;

class Camt053ParserTest {

  private static final Currencies CURRENCIES =
      code -> {
        Integer exponent = Map.of("USD", 2, "JPY", 0, "KWD", 3).get(code);
        return exponent == null ? OptionalInt.empty() : OptionalInt.of(exponent);
      };
  private static final String MARKER = "LOCAL-FILE-CONTENT-7f3a";

  @TempDir Path temp;
  private HttpServer server;
  private final AtomicInteger requests = new AtomicInteger();

  @BeforeEach
  void startServer() throws IOException {
    server = HttpServer.create(new InetSocketAddress(InetAddress.getLoopbackAddress(), 0), 0);
    server.createContext(
        "/",
        exchange -> {
          requests.incrementAndGet();
          byte[] body = ("<!ENTITY x \"" + MARKER + "\">").getBytes(StandardCharsets.US_ASCII);
          exchange.sendResponseHeaders(200, body.length);
          exchange.getResponseBody().write(body);
          exchange.close();
        });
    server.start();
  }

  @AfterEach
  void stopServer() {
    server.stop(0);
  }

  private String url(String path) {
    return "http://127.0.0.1:" + server.getAddress().getPort() + path;
  }

  private Path markerFile() throws IOException {
    Path file = temp.resolve("secret.txt");
    Files.writeString(file, MARKER);
    return file;
  }

  static String entry(String amount, String direction, String status, String inner) {
    return """
      <Ntry>
        <Amt Ccy="USD">%s</Amt>
        <CdtDbtInd>%s</CdtDbtInd>
        <Sts><Cd>%s</Cd></Sts>
        <BookgDt><Dt>2026-12-24</Dt></BookgDt>
        %s
      </Ntry>
    """
        .formatted(amount, direction, status, inner);
  }

  static String statement(String opening, String closing, String currency, String entries) {
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <Document xmlns="urn:iso:std:iso:20022:tech:xsd:camt.053.001.08">
      <BkToCstmrStmt>
        <GrpHdr><MsgId>MSG-1</MsgId><CreDtTm>2026-12-24T23:59:59Z</CreDtTm></GrpHdr>
        <Stmt>
          <Id>STMT-1</Id>
          <Acct><Id><Othr><Id>ACC-1</Id></Othr></Id><Ccy>%s</Ccy></Acct>
          <Bal><Tp><CdOrPrtry><Cd>OPBD</Cd></CdOrPrtry></Tp><Amt Ccy="%s">%s</Amt>
            <CdtDbtInd>CRDT</CdtDbtInd><Dt><Dt>2026-12-24</Dt></Dt></Bal>
          <Bal><Tp><CdOrPrtry><Cd>CLBD</Cd></CdOrPrtry></Tp><Amt Ccy="%s">%s</Amt>
            <CdtDbtInd>CRDT</CdtDbtInd><Dt><Dt>2026-12-24</Dt></Dt></Bal>
          %s
        </Stmt>
      </BkToCstmrStmt>
    </Document>
    """
        .formatted(currency, currency, opening, currency, closing, entries);
  }

  private static final String PAYMENT_CODE =
      "<BkTxCd><Domn><Cd>PMNT</Cd><Fmly><Cd>RCDT</Cd><SubFmlyCd>ESCT</SubFmlyCd></Fmly></Domn>"
          + "</BkTxCd>";
  private static final String CHARGES_CODE =
      "<BkTxCd><Domn><Cd>ACMT</Cd><Fmly><Cd>MDOP</Cd><SubFmlyCd>CHRG</SubFmlyCd></Fmly></Domn>"
          + "</BkTxCd>";

  private static ParsedFile parse(String xml) {
    return Camt053Parser.parse(xml.strip().getBytes(StandardCharsets.UTF_8), CURRENCIES);
  }

  private static RejectReason rejection(String xml) {
    try {
      parse(xml);
    } catch (FileRejection e) {
      return e.reason();
    }
    throw new AssertionError("the document was accepted");
  }

  private static FileRejection rejected(String xml) {
    try {
      parse(xml);
    } catch (FileRejection e) {
      return e;
    }
    throw new AssertionError("the document was accepted");
  }

  @Test
  void bookedEntriesMapToStatementLinesWithTheDocumentedReferencePrecedence() {
    String entries =
        entry(
                "125.50",
                "CRDT",
                "BOOK",
                "<ValDt><Dt>2026-12-23</Dt></ValDt><AcctSvcrRef>BANK-1</AcctSvcrRef>"
                    + PAYMENT_CODE
                    + "<NtryDtls><TxDtls><Refs><EndToEndId>E2E-1</EndToEndId></Refs>"
                    + "<RmtInf><Ustrd>STL:SIM-A:20261223</Ustrd><Ustrd>second</Ustrd></RmtInf>"
                    + "</TxDtls></NtryDtls><AddtlNtryInf>PROCESSOR SETTLEMENT SIM-A</AddtlNtryInf>")
            + entry(
                "20.00",
                "DBIT",
                "BOOK",
                PAYMENT_CODE
                    + "<NtryDtls><TxDtls><Refs><AcctSvcrRef>BANK-2</AcctSvcrRef>"
                    + "<EndToEndId>E2E-2</EndToEndId></Refs></TxDtls></NtryDtls>")
            + entry("3.25", "DBIT", "BOOK", "<AcctSvcrRef>BANK-3</AcctSvcrRef>" + CHARGES_CODE)
            + entry("9.99", "CRDT", "PDNG", "<AcctSvcrRef>BANK-4</AcctSvcrRef>" + PAYMENT_CODE)
            + entry(
                "1.00",
                "CRDT",
                "BOOK",
                "<AcctSvcrRef>BANK-5</AcctSvcrRef>"
                    + PAYMENT_CODE
                    + "<NtryDtls><TxDtls><Refs><EndToEndId>NOTPROVIDED</EndToEndId></Refs>"
                    + "</TxDtls></NtryDtls><AddtlNtryInf>Gift &amp; thanks!</AddtlNtryInf>");

    ParsedFile file = parse(statement("1000.00", "1103.25", "USD", entries));

    assertThat(file.formatVersion()).isEqualTo("camt.053.001.08");
    assertThat(file.currency()).isEqualTo("USD");
    assertThat(file.businessDate()).isEqualTo(LocalDate.of(2026, 12, 24));
    assertThat(file.reference()).isEqualTo("ACC-1");
    assertThat(file.openingBalanceMinor()).hasValue(100_000);
    assertThat(file.closingBalanceMinor()).hasValue(110_325);
    assertThat(file.totalMinor()).isEqualTo(10_325);
    assertThat(List.<ParsedFile.Line>copyOf(file.lines()))
        .containsExactly(
            new ParsedFile.StatementLine(
                1,
                LocalDate.of(2026, 12, 23),
                "BANK-1",
                "PROCESSOR SETTLEMENT SIM-A",
                12_550,
                "STL:SIM-A:20261223"),
            new ParsedFile.StatementLine(
                2, LocalDate.of(2026, 12, 24), "BANK-2", "", -2_000, "E2E-2"),
            new ParsedFile.StatementLine(3, LocalDate.of(2026, 12, 24), "BANK-3", "", -325, "FEE"),
            new ParsedFile.StatementLine(
                5, LocalDate.of(2026, 12, 24), "BANK-5", "Gift   thanks", 100, ""));
  }

  @Test
  void amountsAreExactInTheCurrencyExponentAndExcessPrecisionIsAnError() {
    assertThat(Camt053Parser.minor("12.5", 2)).isEqualTo(1_250);
    assertThat(Camt053Parser.minor("12.500", 2)).isEqualTo(1_250);
    assertThat(Camt053Parser.minor("7", 0)).isEqualTo(7);
    assertThat(Camt053Parser.minor("1.234", 3)).isEqualTo(1_234);
    assertThatThrownBy(() -> Camt053Parser.minor("10.001", 2))
        .isInstanceOf(IllegalArgumentException.class);
    assertThatThrownBy(() -> Camt053Parser.minor("100.5", 0))
        .isInstanceOf(IllegalArgumentException.class);

    String precise =
        entry("10.001", "CRDT", "BOOK", "<AcctSvcrRef>B-1</AcctSvcrRef>" + PAYMENT_CODE);
    assertThat(rejection(statement("0", "10.00", "USD", precise)))
        .isEqualTo(RejectReason.LINE_PARSE_ERROR);
  }

  @Test
  void anUnbalancedStatementOrAMissingBalanceIsRejected() {
    String one = entry("5.00", "CRDT", "BOOK", "<AcctSvcrRef>B-1</AcctSvcrRef>" + PAYMENT_CODE);
    assertThat(rejection(statement("0", "4.00", "USD", one)))
        .isEqualTo(RejectReason.STATEMENT_UNBALANCED);
    String twoOpenings =
        statement("0", "5.00", "USD", one).replace("<Cd>CLBD</Cd>", "<Cd>OPBD</Cd>");
    assertThat(rejection(twoOpenings)).isEqualTo(RejectReason.MALFORMED_BALANCES);
    assertThat(rejection(statement("0", "5.00", "EUR", one)))
        .isEqualTo(RejectReason.UNKNOWN_CURRENCY);
    assertThat(rejection(statement("0", "5.00", "JPY", one)))
        .isEqualTo(RejectReason.LINE_PARSE_ERROR);
  }

  @Test
  void documentsOutsideTheSubsetAreRejectedWhole() {
    String noCode = entry("5.00", "CRDT", "BOOK", "<AcctSvcrRef>B-1</AcctSvcrRef>");
    assertThat(rejection(statement("0", "5.00", "USD", noCode)))
        .isEqualTo(RejectReason.SCHEMA_INVALID);
    String reversal =
        entry("5.00", "CRDT", "BOOK", "<AcctSvcrRef>B-1</AcctSvcrRef>" + PAYMENT_CODE)
            .replace("<Sts>", "<RvslInd>true</RvslInd><Sts>");
    assertThat(rejection(statement("0", "5.00", "USD", reversal)))
        .isEqualTo(RejectReason.SCHEMA_INVALID);
    String future = entry("5.00", "CRDT", "FUTR", "<AcctSvcrRef>B-1</AcctSvcrRef>" + PAYMENT_CODE);
    assertThat(rejection(statement("0", "0", "USD", future)))
        .isEqualTo(RejectReason.SCHEMA_INVALID);
    String other = statement("0", "0", "USD", "").replace("camt.053.001.08", "camt.053.001.02");
    assertThat(rejection(other)).isEqualTo(RejectReason.SCHEMA_INVALID);
    assertThat(rejection("<Document>")).isEqualTo(RejectReason.XML_MALFORMED);
    assertThat(rejection("<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><Document/>"))
        .isEqualTo(RejectReason.XML_MALFORMED);
  }

  @Test
  void aDocumentTypeDeclarationIsRejectedBeforeAnythingIsResolved() throws IOException {
    String file = markerFile().toUri().toString();
    String body = statement("0", "0", "USD", "").replaceFirst("<\\?xml[^>]*>", "");
    List<String> attacks =
        List.of(
            "<!DOCTYPE Document [<!ENTITY x SYSTEM \"" + file + "\">]>",
            "<!DOCTYPE Document [<!ENTITY x SYSTEM \"" + url("/xxe") + "\">]>",
            "<!DOCTYPE Document [<!ENTITY % p SYSTEM \"" + url("/param") + "\"> %p;]>",
            "<!DOCTYPE Document SYSTEM \"" + url("/external.dtd") + "\">",
            "<!DOCTYPE Document>",
            """
            <!DOCTYPE Document [
              <!ENTITY a "aaaaaaaaaa">
              <!ENTITY b "&a;&a;&a;&a;&a;&a;&a;&a;&a;&a;">
              <!ENTITY c "&b;&b;&b;&b;&b;&b;&b;&b;&b;&b;">
              <!ENTITY d "&c;&c;&c;&c;&c;&c;&c;&c;&c;&c;">
              <!ENTITY e "&d;&d;&d;&d;&d;&d;&d;&d;&d;&d;">
              <!ENTITY f "&e;&e;&e;&e;&e;&e;&e;&e;&e;&e;">
              <!ENTITY g "&f;&f;&f;&f;&f;&f;&f;&f;&f;&f;">
              <!ENTITY h "&g;&g;&g;&g;&g;&g;&g;&g;&g;&g;">
            ]>\
            """);
    for (String doctype : attacks) {
      String xml =
          "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
              + doctype
              + body.replace("<MsgId>MSG-1</MsgId>", "<MsgId>&x;</MsgId>");
      FileRejection e = rejected(xml);
      assertThat(e.reason()).as(doctype).isEqualTo(RejectReason.XML_DOCTYPE_FORBIDDEN);
      assertThat(e.detail()).doesNotContain(MARKER);
    }
    assertThat(requests).hasValue(0);
  }

  @Test
  void schemaLocationHintsAndXIncludesAreNeverFollowed() throws IOException {
    String file = markerFile().toUri().toString();
    String hinted =
        statement("0", "0", "USD", "")
            .replace(
                "<Document xmlns=\"urn:iso:std:iso:20022:tech:xsd:camt.053.001.08\">",
                "<Document xmlns=\"urn:iso:std:iso:20022:tech:xsd:camt.053.001.08\""
                    + " xmlns:xsi=\"http://www.w3.org/2001/XMLSchema-instance\""
                    + " xsi:schemaLocation=\"urn:iso:std:iso:20022:tech:xsd:camt.053.001.08 "
                    + url("/evil.xsd")
                    + "\">");
    assertThat(parse(hinted).lines()).isEmpty();

    String included =
        statement("0", "0", "USD", "")
            .replace(
                "<MsgId>MSG-1</MsgId>",
                "<MsgId>MSG-1</MsgId><xi:include xmlns:xi=\"http://www.w3.org/2001/XInclude\""
                    + " href=\""
                    + file
                    + "\" parse=\"text\"/>");
    FileRejection e = rejected(included);
    assertThat(e.reason()).isEqualTo(RejectReason.SCHEMA_INVALID);
    assertThat(e.detail()).doesNotContain(MARKER);
    assertThat(requests).hasValue(0);
  }

  @Test
  void deeplyNestedDocumentsAreRejectedBeforeValidation() {
    StringBuilder xml = new StringBuilder("<Document>");
    for (int i = 0; i < 50_000; i++) {
      xml.append("<a>");
    }
    for (int i = 0; i < 50_000; i++) {
      xml.append("</a>");
    }
    xml.append("</Document>");

    assertThat(rejection(xml.toString())).isEqualTo(RejectReason.XML_TOO_DEEP);
  }

  @Test
  void onlyContentStartingWithAnElementIsTreatedAsXml() {
    assertThat(Camt053Parser.looksLikeXml("  \n<?xml version=\"1.0\"?>".getBytes())).isTrue();
    assertThat(
            Camt053Parser.looksLikeXml(
                new byte[] {(byte) 0xef, (byte) 0xbb, (byte) 0xbf, '<', 'D', '/', '>'}))
        .isTrue();
    assertThat(Camt053Parser.looksLikeXml("H,LLBANKSTMT-1,ACC-1\n".getBytes())).isFalse();
    assertThat(Camt053Parser.looksLikeXml(new byte[0])).isFalse();
  }
}
