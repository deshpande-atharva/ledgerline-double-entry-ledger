package com.ledgerline.reconciliation;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.payouts.PayoutTestSupport;
import io.ledgerline.simulator.BankStatementGenerator;
import io.ledgerline.simulator.SettledOperation;
import io.ledgerline.simulator.SettlementTermsConfig;
import java.nio.charset.StandardCharsets;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.time.format.DateTimeFormatter;
import java.util.ArrayList;
import java.util.Collection;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.stream.Collectors;
import org.springframework.core.io.ByteArrayResource;
import org.springframework.http.HttpHeaders;
import org.springframework.http.MediaType;
import org.springframework.http.client.JdkClientHttpRequestFactory;
import org.springframework.util.LinkedMultiValueMap;
import org.springframework.web.client.RestClient;
import tools.jackson.databind.JsonNode;

/**
 * Base of reconciliation tests: real card payments through the in-JVM simulators, settled and paid
 * out by the platform's jobs, and inbound files written by the simulators from their own records.
 * The simulator's settlement terms mirror the platform's: UTC, cutoff 23:59, lag 0, no refund fee.
 */
public abstract class ReconciliationTestSupport extends PayoutTestSupport {

  protected static final String BANK = "SIMBANK";
  protected static final DateTimeFormatter DAY = DateTimeFormatter.BASIC_ISO_DATE;

  protected static SettlementTermsConfig simulatorTerms(String currency, int bps, long fixedMinor) {
    return new SettlementTermsConfig(
        currency, ZoneOffset.UTC, Set.of(), CUTOFF, 0, bps, fixedMinor, false);
  }

  /** The simulator's settled operations for these payments only; the simulator is shared. */
  protected static List<SettledOperation> operationsOf(
      com.ledgerline.payments.Simulator simulator, Collection<UUID> paymentIds) {
    Set<String> prefixes =
        paymentIds.stream().map(id -> "pay_" + id + "_").collect(Collectors.toSet());
    return simulator.engine().settledOperations().stream()
        .filter(op -> prefixes.stream().anyMatch(p -> op.merchantReference().startsWith(p)))
        .toList();
  }

  protected Response upload(UUID ledgerId, String kind, String source, byte[] content) {
    return upload(ledgerId, kind, source, content, admin);
  }

  protected Response upload(
      UUID ledgerId, String kind, String source, byte[] content, String token) {
    LinkedMultiValueMap<String, Object> form = new LinkedMultiValueMap<>();
    form.add(
        "file",
        new ByteArrayResource(content) {
          @Override
          public String getFilename() {
            return kind.toLowerCase() + ".csv";
          }
        });
    JdkClientHttpRequestFactory factory = new JdkClientHttpRequestFactory();
    factory.setReadTimeout(java.time.Duration.ofSeconds(90));
    return RestClient.builder()
        .baseUrl("http://localhost:" + port)
        .requestFactory(factory)
        .build()
        .post()
        .uri(
            "/v1/ledgers/{ledger}/inbound-files?kind={kind}&source={source}",
            ledgerId,
            kind,
            source)
        .header(HttpHeaders.AUTHORIZATION, "Bearer " + token)
        .contentType(MediaType.MULTIPART_FORM_DATA)
        .body(form)
        .exchange((req, res) ->
            new Response(
                res.getStatusCode().value(), res.getHeaders(), res.getBody().readAllBytes(), json));
  }

  protected JsonNode uploaded(UUID ledgerId, String kind, String source, String content) {
    Response r = upload(ledgerId, kind, source, content.getBytes(StandardCharsets.US_ASCII));
    assertThat(r.status()).as(r.text()).isIn(200, 201);
    return r.json();
  }

  protected JsonNode breaks(UUID ledgerId, String query) {
    Response r = get("/v1/ledgers/" + ledgerId + "/reconciliation-breaks" + query, admin);
    assertThat(r.status()).as(r.text()).isEqualTo(200);
    return r.json().path("breaks");
  }

  protected List<String> openBreakKinds(UUID ledgerId) {
    return stream(breaks(ledgerId, "?open=true&limit=500"))
        .map(b -> b.path("kind").asString())
        .sorted()
        .toList();
  }

  protected static java.util.stream.Stream<JsonNode> stream(JsonNode array) {
    return java.util.stream.StreamSupport.stream(array.spliterator(), false);
  }

  protected static List<String> classifications(String table, UUID fileId) {
    return rows(
        "SELECT classification FROM ledger." + table + " WHERE file_id = ? ORDER BY line_no",
        fileId);
  }

  protected static long staged(String table, UUID fileId) {
    return count("SELECT count(*) FROM ledger." + table + " WHERE file_id = ?", fileId);
  }

  protected static UUID fileId(JsonNode file) {
    return UUID.fromString(file.path("id").asString());
  }

  protected static long bankTransactions(UUID ledgerId) {
    return count(
        "SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = ?"
            + " AND kind IN ('BANK_DEPOSIT','PAYOUT_CLEARED','BANK_FEE')",
        ledgerId);
  }

  protected static String depositReference(String integration, LocalDate date) {
    return "STL:" + integration + ":" + DAY.format(date);
  }

  /** A statement of hand-written lines, with a correct trailer and closing balance. */
  protected static String statement(
      String currency, LocalDate date, long opening, List<String> lines) {
    StringBuilder s = new StringBuilder();
    s.append("H,LLBANKSTMT-1,ACC-1,")
        .append(date)
        .append(',')
        .append(currency)
        .append(',')
        .append(opening)
        .append('\n');
    s.append(
        "record_type,value_date,bank_reference,description,amount_minor,counterparty_reference\n");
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
    s.append("T,")
        .append(lines.size())
        .append(',')
        .append(credits)
        .append(',')
        .append(debits)
        .append(',')
        .append(opening + credits - debits)
        .append('\n');
    return s.toString();
  }

  /**
   * A ledger whose payments settle in one batch per integration, all on one date: {@code
   * amounts.get(i)} holds the payment amounts of integration {@code i}, each captured for a
   * merchant of its own. Fees are zero, so a batch's net is the sum of its payments. With {@code
   * paid}, every merchant's payout is assembled, filed and marked PAID.
   */
  protected MultiBatchLedger multiBatchLedger(
      String prefix, List<List<String>> amounts, boolean paid) {
    Setup s = setUp(prefix + "-1", SIM_A, "USD", 0, "0", 20);
    List<String> integrations = new ArrayList<>();
    Map<String, List<UUID>> payments = new LinkedHashMap<>();
    int merchant = 0;
    for (int i = 0; i < amounts.size(); i++) {
      String integration = prefix + "-" + (i + 1);
      if (i > 0) {
        addProcessor(s.ledgerId(), integration, SIM_A, "USD", 0, "0", 20 - i);
      }
      integrations.add(integration);
      List<UUID> mine = new ArrayList<>();
      for (String amount : amounts.get(i)) {
        UUID m =
            merchant == 0 ? s.merchantId() : merchant(s.ledgerId(), "M" + (merchant + 1), "USD");
        merchant++;
        dailySettings(m, 2, "1.00", "USD");
        mine.add(capturedCard(m, amount, "USD"));
      }
      payments.put(integration, mine);
    }
    LocalDate date = null;
    for (String integration : integrations) {
      List<UUID> txns =
          payments.get(integration).stream()
              .map(ReconciliationTestSupport::captureTransaction)
              .toList();
      settle(integration, s.ledgerId(), "USD", txns);
      date = settlementDateOf(txns);
    }
    if (paid) {
      launchAssembly(s.ledgerId(), "USD", lastBusinessDay());
      launchFile(s.ledgerId(), "USD", lastBusinessDay());
      for (JsonNode payout : payouts(s.ledgerId(), "?status=SUBMITTED")) {
        Response r = post("/v1/payouts/" + payoutId(payout) + "/paid", admin, null);
        assertThat(r.status()).as(r.text()).isEqualTo(200);
      }
    }
    return new MultiBatchLedger(s, integrations, payments, date);
  }

  /** A ledger of {@link #multiBatchLedger}: its integrations in order and their payments. */
  protected record MultiBatchLedger(
      Setup setup, List<String> integrations, Map<String, List<UUID>> payments, LocalDate date) {

    public List<UUID> allPayments() {
      return payments.values().stream().flatMap(List::stream).toList();
    }
  }

  /** The deposits the simulator owes under zero fees for each integration of the ledger. */
  protected List<BankStatementGenerator.Deposit> deposits(MultiBatchLedger ledger) {
    List<BankStatementGenerator.Deposit> deposits = new ArrayList<>();
    for (String integration : ledger.integrations()) {
      deposits.addAll(
          BankStatementGenerator.deposits(
              integration,
              operationsOf(SIM_A, ledger.payments().get(integration)),
              simulatorTerms("USD", 0, 0)));
    }
    return deposits;
  }

  /** The ledger's PAID payouts as the bank paid them. */
  protected List<BankStatementGenerator.PaidPayout> paidPayouts(UUID ledgerId) {
    List<BankStatementGenerator.PaidPayout> paid = new ArrayList<>();
    for (JsonNode p : payouts(ledgerId, "?status=PAID")) {
      paid.add(
          new BankStatementGenerator.PaidPayout(
              payoutId(p),
              new java.math.BigDecimal(p.path("amount").path("amount").asString())
                  .movePointRight(2)
                  .longValueExact()));
    }
    return paid;
  }

  protected static BankStatementGenerator.AgreedFee noFee() {
    return BankStatementGenerator.AgreedFee.NONE;
  }
}
