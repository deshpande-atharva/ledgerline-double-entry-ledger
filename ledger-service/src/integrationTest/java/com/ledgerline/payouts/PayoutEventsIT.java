package com.ledgerline.payouts;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.TestPrincipals;
import com.ledgerline.events.EventsIntegrationTest;
import com.ledgerline.events.v1.EventEnvelope;
import com.ledgerline.ledger.application.LedgerQueryService;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.outbox.EventTopics;
import com.ledgerline.payouts.application.PayoutAssemblyService;
import com.ledgerline.payouts.application.PayoutAssemblyService.Outcome;
import com.ledgerline.payouts.application.PayoutFileService;
import com.ledgerline.payouts.application.PayoutRun;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.webhooks.WebhookApi;
import com.ledgerline.webhooks.WebhookContract;
import com.ledgerline.webhooks.WebhookReceiver;
import com.ledgerline.webhooks.WebhookReceiver.Received;
import com.ledgerline.webhooks.domain.WebhookSignature;
import java.time.DayOfWeek;
import java.time.Duration;
import java.time.LocalDate;
import java.time.ZoneOffset;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.stream.Collectors;
import org.apache.avro.specific.SpecificRecord;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.http.HttpMethod;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Payout state changes end to end: each one is published once on {@code ledgerline.payouts}, keyed
 * and versioned by its payout, and the merchant's endpoint receives the public payout webhooks,
 * which validate against the published schema and never carry the destination token.
 */
class PayoutEventsIT extends EventsIntegrationTest {

  private static final Duration WAIT = Duration.ofSeconds(60);
  private static final String CALENDAR = "PO-EVT";
  private static final String TOKEN = "dtok_" + "abcdefghijklmnopqrstuvwx";

  @Autowired PayoutAssemblyService assembly;
  @Autowired PayoutFileService files;
  @Autowired PlatformTransactionManager transactionManager;
  @Autowired LedgerQueryService ledgerQueries;

  private WebhookReceiver receiver;

  @AfterEach
  void stopReceiver() {
    if (receiver != null) {
      receiver.close();
    }
  }

  private static LocalDate businessDayOnOrAfter(LocalDate day) {
    LocalDate d = day;
    while (d.getDayOfWeek() == DayOfWeek.SATURDAY || d.getDayOfWeek() == DayOfWeek.SUNDAY) {
      d = d.plusDays(1);
    }
    return d;
  }

  private UUID assemble(UUID ledgerId, UUID merchantId, LocalDate date) {
    PayoutRun run =
        new PayoutRun(
            LedgerId.of(ledgerId),
            ledgerQueries.currency(CurrencyCode.of("USD")).orElseThrow(),
            date,
            TestPrincipals.SYSTEM);
    TransactionTemplate tx = new TransactionTemplate(transactionManager);
    Outcome outcome = tx.execute(status -> assembly.assemble(run, merchantId).outcome());
    assertThat(outcome).isEqualTo(Outcome.CREATED);
    tx.executeWithoutResult(status -> files.record(run, 1));
    return eventsUuids(
            "SELECT id FROM ledger.payouts WHERE merchant_id = ? AND payout_date = '" + date + "'",
            merchantId)
        .getFirst();
  }

  private void fundAndPay(PaymentFixture f, String amount) {
    created(
        postTransaction(
            f.ledger().ledgerId(),
            admin,
            key(),
            transfer(f.account("BANK_CASH"), f.wallet(), amount, "USD")));
    UUID payment =
        id(createPayment(key(), walletPayment(f.merchantId(), amount, f.wallet(), "AUTOMATIC")));
    awaitStatus(payment, "CAPTURED", WAIT);
  }

  @Test
  void payoutChangesArePublishedOnceInOrderAndReachTheMerchantAsPayoutWebhooks() {
    resetSimulators();
    PaymentFixture f = fixture(0, "0.00", null);
    UUID ledgerId = f.ledger().ledgerId();
    assertThat(
            post(
                    "/v1/business-calendars",
                    admin,
                    "{\"code\":\"" + CALENDAR + "\",\"timeZone\":\"UTC\"}")
                .status())
        .isIn(201, 409);
    Response settings =
        call(
            HttpMethod.PUT,
            "/v1/merchants/" + f.merchantId() + "/payout-settings",
            admin,
            Map.of(),
            """
            {"schedule":"DAILY","calendarCode":"%s","payoutLagBusinessDays":1,\
            "minimumPayout":{"amount":"1.00","currency":"USD"},"destinationToken":"%s",\
            "destinationLast4":"6789","payoutsEnabled":true,"walletHoldBusinessDays":0}\
            """
                .formatted(CALENDAR, TOKEN));
    assertThat(settings.status()).as(settings.text()).isEqualTo(200);
    receiver = WebhookReceiver.start();
    WebhookApi webhooks = new WebhookApi(this::call);
    WebhookApi.Endpoint endpoint =
        webhooks.register(
            admin,
            f.merchantId(),
            receiver.url("/payouts"),
            "payout.created",
            "payout.paid",
            "payout.returned",
            "payout.canceled");

    LocalDate first = businessDayOnOrAfter(LocalDate.now(ZoneOffset.UTC));
    fundAndPay(f, "30.00");
    UUID returned = assemble(ledgerId, f.merchantId(), first);
    Response r =
        post("/v1/payouts/" + returned + "/returned", admin, "{\"reason\":\"ACCOUNT_CLOSED\"}");
    assertThat(r.status()).as(r.text()).isEqualTo(200);

    LocalDate second = businessDayOnOrAfter(first.plusDays(1));
    UUID paid = assemble(ledgerId, f.merchantId(), second);
    r = post("/v1/payouts/" + paid + "/paid", admin, null);
    assertThat(r.status()).as(r.text()).isEqualTo(200);

    awaitOutboxDrained(WAIT);
    List<Published> published =
        readTopic(EventTopics.PAYOUTS).stream()
            .filter(p -> p.key().equals(returned.toString()) || p.key().equals(paid.toString()))
            .toList();
    Map<String, List<String>> types =
        published.stream()
            .collect(
                Collectors.groupingBy(
                    Published::key,
                    Collectors.mapping(p -> typeOf(p.event()), Collectors.toList())));
    assertThat(types.get(returned.toString()))
        .containsExactly("PayoutCreated", "PayoutSubmitted", "PayoutReturned");
    assertThat(types.get(paid.toString()))
        .containsExactly("PayoutCreated", "PayoutSubmitted", "PayoutPaid");
    for (UUID payout : List.of(returned, paid)) {
      List<EventEnvelope> envelopes =
          published.stream()
              .filter(p -> p.key().equals(payout.toString()))
              .map(p -> envelope(p.event()))
              .toList();
      assertThat(envelopes).extracting(EventEnvelope::getAggregateType).containsOnly("PAYOUT");
      assertThat(envelopes)
          .extracting(EventEnvelope::getAggregateVersion)
          .containsExactly(1L, 2L, 3L);
      assertThat(
              published.stream()
                  .filter(p -> p.key().equals(payout.toString()))
                  .map(Published::partition)
                  .distinct())
          .hasSize(1);
    }
    assertThat(
            eventsCount(
                "SELECT count(*) FROM ledger.outbox_events o JOIN ledger.payout_events e"
                    + " ON e.id = o.source_id WHERE e.payout_id IN (?, ?)",
                returned,
                paid))
        .isEqualTo(6);

    await("four payout webhooks", WAIT, () -> receiver.received("/payouts").size() >= 4);
    List<Received> received = receiver.received("/payouts");
    assertThat(received)
        .extracting(x -> x.header("Ledgerline-Event-Type"))
        .containsExactlyInAnyOrder(
            "payout.created", "payout.returned", "payout.created", "payout.paid");
    for (Received x : received) {
      WebhookContract.assertValid(x.header("Ledgerline-Event-Type"), x.text());
      assertThat(x.text()).doesNotContain("dtok_").contains("\"destination_last4\":\"6789\"");
      assertThat(x.header(WebhookSignature.HEADER)).isNotBlank();
    }
    assertThat(
            eventsCount(
                "SELECT count(*) FROM ledger.webhook_deliveries WHERE endpoint_id = ?",
                endpoint.id()))
        .isEqualTo(4);
  }

  private static UUID created(Response response) {
    assertThat(response.status()).as(response.text()).isEqualTo(201);
    return id(response);
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }

  private static EventEnvelope envelope(SpecificRecord event) {
    return (EventEnvelope) event.get(event.getSchema().getField("envelope").pos());
  }

  private static String typeOf(SpecificRecord event) {
    return event == null ? "unreadable" : event.getSchema().getName();
  }
}
