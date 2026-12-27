package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payouts.application.PayoutAssemblyService;
import com.ledgerline.payouts.application.PayoutFileService;
import com.ledgerline.payouts.application.PayoutRun;
import com.ledgerline.payouts.domain.PayoutDates;
import com.ledgerline.security.Scope;
import com.ledgerline.settlement.application.SettlementJobService;
import com.ledgerline.settlement.domain.BusinessCalendar;
import com.ledgerline.settlement.domain.SettlementDates;
import com.ledgerline.settlement.domain.SettlementTerms;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.webhooks.WebhookApi;
import com.ledgerline.webhooks.WebhookReceiver;
import com.ledgerline.webhooks.WebhookReceiver.Reply;
import com.ledgerline.webhooks.application.WebhookDispatcher;
import io.ledgerline.simulator.Camt053Writer;
import io.ledgerline.simulator.Discrepancy;
import io.ledgerline.simulator.SettlementReportGenerator;
import io.ledgerline.simulator.SettlementTermsConfig;
import java.io.IOException;
import java.math.BigDecimal;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.security.MessageDigest;
import java.security.NoSuchAlgorithmException;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.YearMonth;
import java.time.ZoneOffset;
import java.time.format.DateTimeFormatter;
import java.time.temporal.ChronoUnit;
import java.util.HexFormat;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.core.io.ByteArrayResource;
import org.springframework.http.HttpHeaders;
import org.springframework.http.HttpMethod;
import org.springframework.http.MediaType;
import org.springframework.http.client.JdkClientHttpRequestFactory;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;
import org.springframework.util.LinkedMultiValueMap;
import org.springframework.web.client.RestClient;
import org.testcontainers.containers.Container.ExecResult;

/**
 * Records the database of the current schema version, populated through the public API by the
 * representative flows of every feature, as the starting point of the next upgrade-path test.
 * Excluded from the regular suites; run alone through {@code generateUpgradeFixture} before a
 * change adds migrations.
 */
@Tag("upgrade-fixture")
class UpgradeFixtureGenerator extends CallbacksApiTest {

  @Autowired WebhookDispatcher dispatcher;
  @Autowired SettlementJobService settlementJobs;
  @Autowired PayoutAssemblyService payoutAssembly;
  @Autowired PayoutFileService payoutFiles;
  @Autowired LedgerQueryService ledgerQueries;
  @Autowired PlatformTransactionManager transactionManager;

  @Test
  void recordPopulatedDatabase() throws Exception {
    enableCallbacks(0);
    PaymentFixture f = fixture(290, "0.30", "500.00");
    UUID ledgerId = f.ledger().ledgerId();
    UUID cash = f.account("BANK_CASH");
    UUID wallet = f.wallet();
    UUID merchantPayable = f.account("MERCHANT_PAYABLE");

    ledgerFlows(f, ledgerId, cash, wallet, merchantPayable);
    periodFlows(ledgerId, cash, wallet);
    fxFlows(f, ledgerId, wallet);
    cardFlows(f);
    walletFlows(f, wallet);
    awaitCallbacksSettled();
    webhookFlows(f);
    LocalDate settlementDate = settlementFlows(ledgerId);
    UUID paid = payoutFlows(f, ledgerId);
    reconciliationFlows(ledgerId, settlementDate, paid);

    Response run = post("/v1/ledgers/" + ledgerId + "/verification-runs", admin, null);
    assertThat(run.status()).as(run.text()).isEqualTo(201);
    assertThat(run.json().path("status").asString()).as(run.text()).isEqualTo("PASSED");

    dump();
  }

  private void ledgerFlows(
      PaymentFixture f, UUID ledgerId, UUID cash, UUID wallet, UUID merchantPayable)
      throws SQLException {
    UUID transfer =
        created(postTransaction(ledgerId, admin, key(), transfer(cash, wallet, "40.00", "USD")));
    created(postWithKey("/v1/transactions/" + transfer + "/reversal", admin, key(), null));
    setAdjustmentThreshold(ledgerId, "USD", 10);
    created(
        postTransaction(
            ledgerId,
            admin,
            key(),
            """
            {"kind":"ADJUSTMENT","reason":"bank fee correction","adjustsTransactionId":"%s",\
            "entries":[\
            {"accountId":"%s","direction":"DEBIT","amount":{"amount":"0.10","currency":"USD"}},\
            {"accountId":"%s","direction":"CREDIT","amount":{"amount":"0.10","currency":"USD"}}]}\
            """
                .formatted(transfer, f.account("WRITE_OFF_EXPENSE"), f.account("SUSPENSE"))));

    String path = "/v1/ledgers/" + ledgerId + "/holds";
    UUID captured =
        created(postWithKey(path, admin, key(), holdBody(wallet, merchantPayable, "12.00")));
    assertThat(
            postWithKey(
                    "/v1/holds/" + captured + "/capture",
                    admin,
                    key(),
                    "{\"amount\":{\"amount\":\"9.00\",\"currency\":\"USD\"}}")
                .status())
        .isEqualTo(200);
    UUID released =
        created(postWithKey(path, admin, key(), holdBody(wallet, merchantPayable, "7.00")));
    assertThat(postWithKey("/v1/holds/" + released + "/release", admin, key(), null).status())
        .isEqualTo(200);
    created(postWithKey(path, admin, key(), holdBody(wallet, merchantPayable, "3.00")));
  }

  private void periodFlows(UUID ledgerId, UUID cash, UUID wallet) {
    YearMonth previous = YearMonth.now(ZoneOffset.UTC).minusMonths(1);
    Instant start = previous.atDay(1).atStartOfDay(ZoneOffset.UTC).toInstant();
    Instant end = previous.plusMonths(1).atDay(1).atStartOfDay(ZoneOffset.UTC).toInstant();
    UUID period =
        created(
            post(
                "/v1/ledgers/" + ledgerId + "/periods",
                admin,
                "{\"startsAt\":\"%s\",\"endsAt\":\"%s\"}".formatted(start, end)));
    created(
        postTransaction(
            ledgerId,
            admin,
            key(),
            transfer(cash, wallet, "25.00", "USD")
                .replace(
                    "{\"description\"",
                    "{\"effectiveAt\":\"%s\",\"description\""
                        .formatted(start.plus(10, ChronoUnit.DAYS)))));
    Response closed = post("/v1/periods/" + period + "/close", admin, null);
    assertThat(closed.status()).as(closed.text()).isEqualTo(200);
  }

  private void fxFlows(PaymentFixture f, UUID ledgerId, UUID wallet) {
    String accounts = "/v1/ledgers/" + ledgerId + "/accounts";
    UUID eurWallet =
        created(
            post(
                accounts,
                admin,
                """
                {"code":"EUR_WALLET","name":"EUR wallet","type":"LIABILITY",\
                "normalBalance":"CREDIT","currency":"EUR","allowNegative":false}\
                """));
    created(
        post(
            accounts,
            admin,
            """
            {"code":"FX_POSITION_EUR","name":"FX position EUR","type":"ASSET",\
            "normalBalance":"DEBIT","currency":"EUR","allowNegative":true,\
            "systemRole":"FX_POSITION"}\
            """));
    created(
        postWithKey(
            "/v1/ledgers/" + ledgerId + "/fx-conversions",
            admin,
            key(),
            """
            {"sourceAccountId":"%s","targetAccountId":"%s",\
            "sourceAmount":{"amount":"10.00","currency":"USD"},"rate":"1.0845",\
            "rateSource":"treasury-desk","quoteReference":"quote-upgrade",\
            "externalReference":"fx-upgrade"}\
            """
                .formatted(wallet, eurWallet)));
  }

  private void cardFlows(PaymentFixture f) {
    UUID automatic = payment(cardPayment(f.merchantId(), "100.00", "tok_visa_ok", "AUTOMATIC"));
    awaitStatus(automatic, "CAPTURED", Duration.ofSeconds(10));
    UUID refundedPartly = id(refund(automatic, key(), "30.00"));
    awaitRefund(refundedPartly, "SUCCEEDED", Duration.ofSeconds(10));

    UUID full = payment(cardPayment(f.merchantId(), "20.00", "tok_visa_ok", "AUTOMATIC"));
    awaitStatus(full, "CAPTURED", Duration.ofSeconds(10));
    awaitRefund(id(refund(full, key(), "20.00")), "SUCCEEDED", Duration.ofSeconds(10));

    UUID partial = payment(cardPayment(f.merchantId(), "50.00", "tok_visa_ok", "MANUAL"));
    awaitStatus(partial, "AUTHORIZED", Duration.ofSeconds(10));
    capture(partial, key(), "35.00");
    awaitStatus(partial, "CAPTURED", Duration.ofSeconds(10));

    UUID canceled = payment(cardPayment(f.merchantId(), "15.00", "tok_visa_ok", "MANUAL"));
    awaitStatus(canceled, "AUTHORIZED", Duration.ofSeconds(10));
    cancel(canceled, key());
    awaitStatus(canceled, "CANCELED", Duration.ofSeconds(10));

    UUID open = payment(cardPayment(f.merchantId(), "60.00", "tok_visa_ok", "MANUAL"));
    awaitStatus(open, "AUTHORIZED", Duration.ofSeconds(10));

    UUID declined =
        payment(cardPayment(f.merchantId(), "20.00", "tok_sim_authorize_decline", "AUTOMATIC"));
    awaitStatus(declined, "DECLINED", Duration.ofSeconds(10));
  }

  private void walletFlows(PaymentFixture f, UUID wallet) {
    UUID captured = payment(walletPayment(f.merchantId(), "40.00", wallet, "AUTOMATIC"));
    awaitStatus(captured, "CAPTURED", Duration.ofSeconds(10));
    awaitRefund(id(refund(captured, key(), "10.00")), "SUCCEEDED", Duration.ofSeconds(10));

    UUID open = payment(walletPayment(f.merchantId(), "8.00", wallet, "MANUAL"));
    awaitStatus(open, "AUTHORIZED", Duration.ofSeconds(10));

    UUID canceled = payment(walletPayment(f.merchantId(), "6.00", wallet, "MANUAL"));
    awaitStatus(canceled, "AUTHORIZED", Duration.ofSeconds(10));
    cancel(canceled, key());
    awaitStatus(canceled, "CANCELED", Duration.ofSeconds(10));
  }

  private LocalDate settlementFlows(UUID ledgerId) {
    Response calendar =
        post("/v1/business-calendars", admin, "{\"code\":\"FIX-UTC\",\"timeZone\":\"UTC\"}");
    assertThat(calendar.status()).as(calendar.text()).isEqualTo(201);
    Response holiday =
        call(
            HttpMethod.PUT,
            "/v1/business-calendars/FIX-UTC/holidays/" + LocalDate.now(ZoneOffset.UTC).plusYears(1),
            admin,
            Map.of(),
            "{\"name\":\"Fixture holiday\"}");
    assertThat(holiday.status()).as(holiday.text()).isEqualTo(200);
    Response terms =
        call(
            HttpMethod.PUT,
            "/v1/processor-integrations/SIM-A/settlement-terms/USD",
            admin,
            Map.of(),
            "{\"calendar\":\"FIX-UTC\",\"cutoffLocalTime\":\"23:59\","
                + "\"settlementLagBusinessDays\":0}");
    assertThat(terms.status()).as(terms.text()).isEqualTo(200);
    Response fees =
        call(
            HttpMethod.PUT,
            "/v1/processor-integrations/SIM-A/fee-schedules/USD",
            admin,
            Map.of(),
            "{\"feeBps\":150,\"feeFixed\":{\"amount\":\"0.10\",\"currency\":\"USD\"},"
                + "\"refundFeePolicy\":\"NONE\"}");
    assertThat(fees.status()).as(fees.text()).isEqualTo(200);
    LocalDate settlementDate =
        SettlementDates.settlementDate(
            Instant.now(),
            new SettlementTerms(
                UUID.randomUUID(), CurrencyCode.of("USD"), "FIX-UTC", LocalTime.of(23, 59), 0),
            new BusinessCalendar("FIX-UTC", ZoneOffset.UTC, Set.of()));
    SettlementJobService.JobView job =
        settlementJobs.launch(
            "SIM-A",
            LedgerId.of(ledgerId),
            CurrencyCode.of("USD"),
            settlementDate,
            TestPrincipals.SYSTEM);
    assertThat(job.status()).as(job.exitDescription()).isEqualTo("COMPLETED");
    return settlementDate;
  }

  private UUID payoutFlows(PaymentFixture f, UUID ledgerId) {
    payoutSettings(f, "fixturefixturefixture000");
    BusinessCalendar calendar = new BusinessCalendar("FIX-UTC", ZoneOffset.UTC, Set.of());
    LocalDate first = PayoutDates.onOrAfter(calendar, LocalDate.now(ZoneOffset.UTC));
    UUID returned = assembledAndSubmitted(f, ledgerId, first);
    Response r =
        post("/v1/payouts/" + returned + "/returned", admin, "{\"reason\":\"ACCOUNT_CLOSED\"}");
    assertThat(r.status()).as(r.text()).isEqualTo(200);
    payoutSettings(f, "fixturefixturefixture001");
    UUID paid = assembledAndSubmitted(f, ledgerId, calendar.nextBusinessDay(first));
    r = post("/v1/payouts/" + paid + "/paid", admin, null);
    assertThat(r.status()).as(r.text()).isEqualTo(200);
    return paid;
  }

  private void reconciliationFlows(UUID ledgerId, LocalDate settlementDate, UUID paid)
      throws SQLException {
    SettlementTermsConfig terms =
        new SettlementTermsConfig(
            "USD", ZoneOffset.UTC, Set.of(), LocalTime.of(23, 59), 0, 150, 10, false);
    String report =
        new SettlementReportGenerator()
            .generate(
                SIM_A.engine().settledOperations(),
                terms,
                settlementDate,
                "SIM-USD-" + DateTimeFormatter.BASIC_ISO_DATE.format(settlementDate),
                7,
                Map.of(Discrepancy.AMOUNT_MISMATCH, 0.5))
            .csv();
    reconciled(upload(ledgerId, "SETTLEMENT_REPORT", "SIM-A", report));

    UUID payoutFile =
        UUID.fromString(text("SELECT payout_file_id::text FROM ledger.payouts WHERE id = ?", paid));
    long paidMinor = count("SELECT amount_minor FROM ledger.payouts WHERE id = ?", paid);
    String paidAmount = BigDecimal.valueOf(paidMinor, 2).toPlainString();
    String body =
        "H,LLPAYOUTSTATUS-1,%s,%s,USD,BANKREF-FIXTURE\n"
                .formatted(
                    payoutFile,
                    text("SELECT payout_date::text FROM ledger.payouts WHERE id = ?", paid))
            + "record_type,payout_id,status,amount,return_reason\n"
            + "D,%s,PAID,%s,\n".formatted(paid, paidAmount);
    reconciled(
        upload(
            ledgerId,
            "PAYOUT_STATUS",
            "SIMBANK",
            body + "T,1," + paidAmount + ",0.00," + sha256(body) + "\n"));

    long net =
        count("SELECT net_minor FROM ledger.settlement_batches WHERE ledger_id = ?", ledgerId);
    LocalDate today = LocalDate.now(ZoneOffset.UTC);
    String camt =
        Camt053Writer.write(
            "ACC-1",
            "USD",
            today,
            100_000,
            100_000 + 2 * net,
            List.of(
                new Camt053Writer.Entry(settlementDate, "FIX-0", "SETTLEMENT", net, ""),
                new Camt053Writer.Entry(settlementDate, "FIX-1", "TRANSFER", net, "REF-UNKNOWN")));
    reconciled(upload(ledgerId, "BANK_STATEMENT", "SIMBANK", camt));
    manualMatchFlows(ledgerId);

    List<String> lines =
        List.of(
            today + ",FIX-2,PAYOUT,-" + paidMinor + ",PAYOUT:" + paid,
            today + ",FIX-3,SERVICE CHARGE,-700,FEE",
            today + ",FIX-4,INTEREST,1,REF-FIXTURE");
    reconciled(
        upload(ledgerId, "BANK_STATEMENT", "SIMBANK", statement(today, 100_000 + 2 * net, lines)));

    Response open = get("/v1/ledgers/" + ledgerId + "/reconciliation-breaks?open=true", admin);
    assertThat(open.status()).as(open.text()).isEqualTo(200);
    String creditBreak = null;
    for (var b : open.json().path("breaks")) {
      if (b.path("kind").asString().equals("UNEXPECTED_CREDIT")) {
        creditBreak = b.path("id").asString();
      }
    }
    assertThat(creditBreak).as(open.text()).isNotNull();
    String deposit =
        text(
            "SELECT id::text FROM ledger.ledger_transactions WHERE ledger_id = ?"
                + " AND kind = 'BANK_DEPOSIT'",
            ledgerId);
    UUID approval =
        created(
            postWithKey(
                "/v1/ledgers/" + ledgerId + "/approval-requests",
                admin,
                key(),
                """
                {"action":"WRITE_OFF","reason":"unidentified bank credit","breakId":"%s",\
                "adjustment":{"description":"unidentified bank credit","adjustsTransactionId":"%s",\
                "entries":[\
                {"accountId":"%s","direction":"DEBIT","amount":{"amount":"0.01","currency":"USD"}},\
                {"accountId":"%s","direction":"CREDIT","amount":{"amount":"0.01","currency":"USD"}}]}}\
                """
                    .formatted(
                        creditBreak,
                        deposit,
                        systemAccount(ledgerId, "BANK_CASH"),
                        text(
                            "SELECT id::text FROM ledger.accounts WHERE ledger_id = ?"
                                + " AND code = 'SUSPENSE'",
                            ledgerId))));
    Response resolved =
        postWithKey(
            "/v1/approval-requests/" + approval + "/approve",
            issueKey(Scope.LEDGER_READ, Scope.LEDGER_APPROVE),
            key(),
            "{\"note\":\"credit accepted\"}");
    assertThat(resolved.status()).as(resolved.text()).isEqualTo(200);

    created(
        postWithKey(
            "/v1/ledgers/" + ledgerId + "/approval-requests",
            admin,
            key(),
            """
            {"action":"ADJUSTMENT","reason":"pending bank correction",\
            "adjustment":{"description":"pending bank correction","entries":[\
            {"accountId":"%s","direction":"DEBIT","amount":{"amount":"0.02","currency":"USD"}},\
            {"accountId":"%s","direction":"CREDIT","amount":{"amount":"0.02","currency":"USD"}}]}}\
            """
                .formatted(
                    systemAccount(ledgerId, "BANK_CASH"),
                    text(
                        "SELECT id::text FROM ledger.accounts WHERE ledger_id = ?"
                            + " AND code = 'SUSPENSE'",
                        ledgerId))));
  }

  /**
   * Two unreferenced credits of the deposit amount are both ambiguous with the batch as their
   * candidate; one is matched manually through an approval, the other stays open.
   */
  private void manualMatchFlows(UUID ledgerId) {
    Response open = get("/v1/ledgers/" + ledgerId + "/reconciliation-breaks?open=true", admin);
    assertThat(open.status()).as(open.text()).isEqualTo(200);
    List<String> ambiguous = new java.util.ArrayList<>();
    for (var b : open.json().path("breaks")) {
      if (b.path("kind").asString().equals("AMBIGUOUS_MATCH")) {
        ambiguous.add(b.path("id").asString());
      }
    }
    assertThat(ambiguous).as(open.text()).hasSize(2);
    Response candidates =
        get("/v1/reconciliation-breaks/" + ambiguous.get(0) + "/candidates", admin);
    assertThat(candidates.status()).as(candidates.text()).isEqualTo(200);
    String candidate = candidates.json().path("items").get(0).path("id").asString();
    UUID request =
        created(
            postWithKey(
                "/v1/reconciliation-breaks/" + ambiguous.get(0) + "/manual-match-requests",
                admin,
                key(),
                "{\"candidateId\":\"%s\",\"reason\":\"deposit identified\"}".formatted(candidate)));
    Response approved =
        postWithKey(
            "/v1/approval-requests/" + request + "/approve",
            issueKey(Scope.LEDGER_READ, Scope.LEDGER_APPROVE),
            key(),
            "{\"note\":\"matches the batch\"}");
    assertThat(approved.status()).as(approved.text()).isEqualTo(200);
    assertThat(approved.json().path("status").asString()).isEqualTo("EXECUTED");
  }

  private static void reconciled(Response response) {
    assertThat(response.status()).as(response.text()).isIn(200, 201);
    assertThat(response.json().path("status").asString())
        .as(response.text())
        .isEqualTo("RECONCILED");
  }

  private static String systemAccount(UUID ledgerId, String role) throws SQLException {
    return text(
        "SELECT id::text FROM ledger.accounts WHERE ledger_id = ? AND currency = 'USD'"
            + " AND system_role = '"
            + role
            + "'",
        ledgerId);
  }

  private static String statement(LocalDate date, long opening, List<String> lines) {
    StringBuilder s = new StringBuilder();
    s.append("H,LLBANKSTMT-1,ACC-1,").append(date).append(",USD,").append(opening).append('\n');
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

  private Response upload(UUID ledgerId, String kind, String source, String content) {
    LinkedMultiValueMap<String, Object> form = new LinkedMultiValueMap<>();
    form.add(
        "file",
        new ByteArrayResource(content.getBytes(StandardCharsets.US_ASCII)) {
          @Override
          public String getFilename() {
            return kind.toLowerCase(java.util.Locale.ROOT) + ".csv";
          }
        });
    JdkClientHttpRequestFactory factory = new JdkClientHttpRequestFactory();
    factory.setReadTimeout(Duration.ofSeconds(90));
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
        .header(HttpHeaders.AUTHORIZATION, "Bearer " + admin)
        .contentType(MediaType.MULTIPART_FORM_DATA)
        .body(form)
        .exchange((req, res) ->
            new Response(
                res.getStatusCode().value(), res.getHeaders(), res.getBody().readAllBytes(), json));
  }

  private static String sha256(String text) {
    try {
      return HexFormat.of()
          .formatHex(
              MessageDigest.getInstance("SHA-256")
                  .digest(text.getBytes(StandardCharsets.US_ASCII)));
    } catch (NoSuchAlgorithmException e) {
      throw new IllegalStateException(e);
    }
  }

  private static String text(String sql, Object parameter) throws SQLException {
    try (Connection connection = connectAsOwner();
        PreparedStatement statement = connection.prepareStatement(sql)) {
      statement.setObject(1, parameter);
      try (ResultSet rs = statement.executeQuery()) {
        assertThat(rs.next()).as(sql).isTrue();
        return rs.getString(1);
      }
    }
  }

  private void payoutSettings(PaymentFixture f, String token) {
    Response settings =
        call(
            HttpMethod.PUT,
            "/v1/merchants/" + f.merchantId() + "/payout-settings",
            admin,
            Map.of(),
            "{\"schedule\":\"DAILY\",\"calendarCode\":\"FIX-UTC\",\"payoutLagBusinessDays\":1,"
                + "\"minimumPayout\":{\"amount\":\"1.00\",\"currency\":\"USD\"},"
                + "\"destinationToken\":\"dtok_"
                + token
                + "\",\"destinationLast4\":\"4242\","
                + "\"payoutsEnabled\":true,\"walletHoldBusinessDays\":0}");
    assertThat(settings.status()).as(settings.text()).isEqualTo(200);
  }

  private UUID assembledAndSubmitted(PaymentFixture f, UUID ledgerId, LocalDate date) {
    PayoutRun run =
        new PayoutRun(
            LedgerId.of(ledgerId),
            ledgerQueries.currency(CurrencyCode.of("USD")).orElseThrow(),
            date,
            TestPrincipals.SYSTEM);
    TransactionTemplate tx = new TransactionTemplate(transactionManager);
    PayoutAssemblyService.Outcome outcome =
        tx.execute(status -> payoutAssembly.assemble(run, f.merchantId()).outcome());
    assertThat(outcome).isEqualTo(PayoutAssemblyService.Outcome.CREATED);
    tx.executeWithoutResult(status -> payoutFiles.record(run, 1));
    Response listed = get("/v1/ledgers/" + ledgerId + "/payouts?status=SUBMITTED", admin);
    assertThat(listed.status()).as(listed.text()).isEqualTo(200);
    return UUID.fromString(listed.json().path("payouts").get(0).path("id").asString());
  }

  private UUID payment(String body) {
    Response response = createPayment(key(), body);
    assertThat(response.status()).as(response.text()).isIn(201, 202);
    return id(response);
  }

  private static UUID created(Response response) {
    assertThat(response.status()).as(response.text()).isEqualTo(201);
    return id(response);
  }

  private void webhookFlows(PaymentFixture f) {
    WebhookApi webhooks = new WebhookApi(this::call);
    try (WebhookReceiver receiver = WebhookReceiver.start()) {
      receiver.script("/retry", Reply.status(500));
      WebhookApi.Endpoint accepting =
          webhooks.register(
              admin, f.merchantId(), receiver.url("/ok"), "payment.captured", "refund.succeeded");
      Response rotated = webhooks.rotate(admin, accepting.id(), key());
      assertThat(rotated.status()).as(rotated.text()).isEqualTo(201);
      WebhookApi.Endpoint retrying =
          webhooks.register(admin, f.merchantId(), receiver.url("/retry"), "payment.refunded");
      WebhookApi.Endpoint disabled =
          webhooks.register(admin, f.merchantId(), receiver.url("/off"), "payment.canceled");
      assertThat(webhooks.test(admin, accepting.id()).status()).isEqualTo(202);
      assertThat(webhooks.test(admin, retrying.id()).status()).isEqualTo(202);
      long deadline = System.nanoTime() + Duration.ofSeconds(20).toNanos();
      while (receiver.received("/ok").isEmpty() || receiver.received("/retry").isEmpty()) {
        if (System.nanoTime() > deadline) {
          throw new AssertionError("test webhooks were not dispatched");
        }
        dispatcher.dispatchBatch();
        sleep(200);
      }
      Response off = webhooks.patch(admin, disabled.id(), "{\"status\":\"DISABLED\"}");
      assertThat(off.status()).as(off.text()).isEqualTo(200);
    }
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }

  private static String holdBody(UUID source, UUID destination, String amount) {
    return """
    {"sourceAccountId":"%s","destinationAccountId":"%s",\
    "amount":{"amount":"%s","currency":"USD"},"expiresAt":"%s"}\
    """
        .formatted(source, destination, amount, Instant.now().plus(1, ChronoUnit.DAYS));
  }

  private static void awaitCallbacksSettled() throws SQLException {
    long deadline = System.nanoTime() + Duration.ofSeconds(20).toNanos();
    long seen = -1;
    while (true) {
      long total = scalar("SELECT count(*) FROM ledger.processor_callbacks");
      long pending =
          scalar("SELECT count(*) FROM ledger.processor_callbacks WHERE status = 'PENDING'");
      if (total == seen && pending == 0) {
        return;
      }
      if (System.nanoTime() > deadline) {
        throw new AssertionError("callbacks still arriving or pending");
      }
      seen = total;
      sleep(1_000);
    }
  }

  private static long scalar(String sql) throws SQLException {
    try (Connection connection = connectAsOwner();
        Statement statement = connection.createStatement();
        ResultSet rs = statement.executeQuery(sql)) {
      rs.next();
      return rs.getLong(1);
    }
  }

  private static void dump() throws SQLException, IOException, InterruptedException {
    String version =
        Long.toString(
            scalar("SELECT max(version::int) FROM ledger.flyway_schema_history WHERE success"));
    ExecResult result =
        POSTGRES.execInContainer(
            "pg_dump", "--username", POSTGRES.getUsername(), "--dbname", DATABASE);
    assertThat(result.getExitCode()).as(result.getStderr()).isZero();
    Path directory = Path.of(System.getProperty("ledgerline.upgrade.fixture-dir"));
    Files.createDirectories(directory);
    Files.writeString(
        directory.resolve("V" + version + ".sql"), result.getStdout(), StandardCharsets.UTF_8);
  }
}
