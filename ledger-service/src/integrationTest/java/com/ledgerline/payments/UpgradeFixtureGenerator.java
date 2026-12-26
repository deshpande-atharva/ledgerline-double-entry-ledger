package com.ledgerline.payments;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.TestPrincipals;
import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.payouts.application.PayoutAssemblyService;
import com.ledgerline.payouts.application.PayoutFileService;
import com.ledgerline.payouts.application.PayoutRun;
import com.ledgerline.payouts.domain.PayoutDates;
import com.ledgerline.settlement.application.SettlementJobService;
import com.ledgerline.settlement.domain.BusinessCalendar;
import com.ledgerline.settlement.domain.SettlementDates;
import com.ledgerline.settlement.domain.SettlementTerms;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.webhooks.WebhookApi;
import com.ledgerline.webhooks.WebhookReceiver;
import com.ledgerline.webhooks.WebhookReceiver.Reply;
import com.ledgerline.webhooks.application.WebhookDispatcher;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.Path;
import java.sql.Connection;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.sql.Statement;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.YearMonth;
import java.time.ZoneOffset;
import java.time.temporal.ChronoUnit;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import org.junit.jupiter.api.Tag;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.HttpMethod;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;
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
    settlementFlows(ledgerId);
    payoutFlows(f, ledgerId);

    Response run = post("/v1/ledgers/" + ledgerId + "/verification-runs", admin, null);
    assertThat(run.status()).as(run.text()).isEqualTo(201);
    assertThat(run.json().path("status").asString()).as(run.text()).isEqualTo("PASSED");

    dump();
  }

  private void ledgerFlows(
      PaymentFixture f, UUID ledgerId, UUID cash, UUID wallet, UUID merchantPayable) {
    UUID transfer =
        created(postTransaction(ledgerId, admin, key(), transfer(cash, wallet, "40.00", "USD")));
    created(postWithKey("/v1/transactions/" + transfer + "/reversal", admin, key(), null));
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

  private void settlementFlows(UUID ledgerId) {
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
  }

  private void payoutFlows(PaymentFixture f, UUID ledgerId) {
    Response settings =
        call(
            HttpMethod.PUT,
            "/v1/merchants/" + f.merchantId() + "/payout-settings",
            admin,
            Map.of(),
            "{\"schedule\":\"DAILY\",\"calendarCode\":\"FIX-UTC\",\"payoutLagBusinessDays\":1,"
                + "\"minimumPayout\":{\"amount\":\"1.00\",\"currency\":\"USD\"},"
                + "\"destinationToken\":\"dtok_"
                + "fixturefixturefixture000\",\"destinationLast4\":\"4242\","
                + "\"payoutsEnabled\":true,\"walletHoldBusinessDays\":0}");
    assertThat(settings.status()).as(settings.text()).isEqualTo(200);
    BusinessCalendar calendar = new BusinessCalendar("FIX-UTC", ZoneOffset.UTC, Set.of());
    LocalDate first = PayoutDates.onOrAfter(calendar, LocalDate.now(ZoneOffset.UTC));
    UUID returned = assembledAndSubmitted(f, ledgerId, first);
    Response r =
        post("/v1/payouts/" + returned + "/returned", admin, "{\"reason\":\"ACCOUNT_CLOSED\"}");
    assertThat(r.status()).as(r.text()).isEqualTo(200);
    UUID paid = assembledAndSubmitted(f, ledgerId, calendar.nextBusinessDay(first));
    r = post("/v1/payouts/" + paid + "/paid", admin, null);
    assertThat(r.status()).as(r.text()).isEqualTo(200);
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
