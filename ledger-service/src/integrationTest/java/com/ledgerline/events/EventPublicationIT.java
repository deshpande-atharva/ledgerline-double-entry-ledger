package com.ledgerline.events;

import static org.assertj.core.api.Assertions.assertThat;

import com.ledgerline.TestPrincipals;
import com.ledgerline.events.v1.EventEnvelope;
import com.ledgerline.events.v1.LedgerTransactionPosted;
import com.ledgerline.events.v1.PostedEntry;
import com.ledgerline.events.v1.SettlementBatchClosed;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.outbox.EventTopics;
import com.ledgerline.settlement.application.SettlementJobService;
import com.ledgerline.settlement.application.SettlementJobService.JobView;
import com.ledgerline.settlement.domain.BusinessCalendar;
import com.ledgerline.settlement.domain.SettlementDates;
import com.ledgerline.settlement.domain.SettlementTerms;
import com.ledgerline.shared.money.CurrencyCode;
import java.sql.Connection;
import java.sql.PreparedStatement;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.time.Duration;
import java.time.Instant;
import java.time.LocalDate;
import java.time.LocalTime;
import java.time.YearMonth;
import java.time.ZoneOffset;
import java.time.temporal.ChronoUnit;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashSet;
import java.util.List;
import java.util.Map;
import java.util.Set;
import java.util.UUID;
import java.util.stream.Collectors;
import org.apache.avro.specific.SpecificRecord;
import org.junit.jupiter.api.BeforeAll;
import org.junit.jupiter.api.Test;
import org.junit.jupiter.api.TestInstance;
import org.springframework.beans.factory.annotation.Autowired;

@TestInstance(TestInstance.Lifecycle.PER_CLASS)
class EventPublicationIT extends EventsIntegrationTest {

  private PaymentFixture f;
  private UUID cardPayment;
  private UUID walletPayment;
  private LocalDate settlementDate;
  private JobView settlementJob;
  private JobView settlementRelaunch;

  @Autowired private SettlementJobService settlementJobs;

  @BeforeAll
  void runRepresentativeFlows() {
    resetSimulators();
    f = fixture(290, "0.30", "500.00");
    UUID ledgerId = f.ledger().ledgerId();
    UUID cash = f.account("BANK_CASH");
    UUID wallet = f.wallet();

    UUID transfer =
        created(postTransaction(ledgerId, admin, key(), transfer(cash, wallet, "40.00", "USD")));
    created(postWithKey("/v1/transactions/" + transfer + "/reversal", admin, key(), null));

    UUID hold =
        created(
            postWithKey(
                "/v1/ledgers/" + ledgerId + "/holds",
                admin,
                key(),
                """
                {"sourceAccountId":"%s","destinationAccountId":"%s",\
                "amount":{"amount":"12.00","currency":"USD"},"expiresAt":"%s"}\
                """
                    .formatted(
                        wallet, f.merchantPayable(), Instant.now().plus(1, ChronoUnit.DAYS))));
    assertThat(
            postWithKey("/v1/holds/" + hold + "/capture", admin, key(), amountBody("9.00"))
                .status())
        .isEqualTo(200);

    YearMonth previous = YearMonth.now(ZoneOffset.UTC).minusMonths(1);
    Instant start = previous.atDay(1).atStartOfDay(ZoneOffset.UTC).toInstant();
    Instant end = previous.plusMonths(1).atDay(1).atStartOfDay(ZoneOffset.UTC).toInstant();
    UUID period =
        created(
            post(
                "/v1/ledgers/" + ledgerId + "/periods",
                admin,
                "{\"startsAt\":\"%s\",\"endsAt\":\"%s\"}".formatted(start, end)));
    assertThat(post("/v1/periods/" + period + "/close", admin, null).status()).isEqualTo(200);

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
            "rateSource":"treasury-desk","quoteReference":"quote-events"}\
            """
                .formatted(wallet, eurWallet)));

    cardPayment =
        id(createPayment(key(), cardPayment(f.merchantId(), "100.00", "tok_visa_ok", "AUTOMATIC")));
    awaitStatus(cardPayment, "CAPTURED", Duration.ofSeconds(10));
    awaitRefund(id(refund(cardPayment, key(), "30.00")), "SUCCEEDED", Duration.ofSeconds(10));
    awaitRefund(id(refund(cardPayment, key(), "70.00")), "SUCCEEDED", Duration.ofSeconds(10));

    walletPayment =
        id(createPayment(key(), walletPayment(f.merchantId(), "40.00", wallet, "MANUAL")));
    awaitStatus(walletPayment, "AUTHORIZED", Duration.ofSeconds(10));
    assertThat(cancel(walletPayment, key()).status()).isIn(200, 201);
    awaitStatus(walletPayment, "CANCELED", Duration.ofSeconds(10));

    settle(ledgerId);

    awaitOutboxDrained(Duration.ofSeconds(60));
  }

  private void settle(UUID ledgerId) {
    assertThat(
            post("/v1/business-calendars", admin, "{\"code\":\"EVT-UTC\",\"timeZone\":\"UTC\"}")
                .status())
        .isIn(201, 409);
    assertThat(
            call(
                    org.springframework.http.HttpMethod.PUT,
                    "/v1/processor-integrations/SIM-A/settlement-terms/USD",
                    admin,
                    Map.of(),
                    "{\"calendar\":\"EVT-UTC\",\"cutoffLocalTime\":\"23:59\","
                        + "\"settlementLagBusinessDays\":0}")
                .status())
        .isEqualTo(200);
    assertThat(
            call(
                    org.springframework.http.HttpMethod.PUT,
                    "/v1/processor-integrations/SIM-A/fee-schedules/USD",
                    admin,
                    Map.of(),
                    "{\"feeBps\":100,\"feeFixed\":{\"amount\":\"0\",\"currency\":\"USD\"},"
                        + "\"refundFeePolicy\":\"NONE\"}")
                .status())
        .isEqualTo(200);
    settlementDate =
        SettlementDates.settlementDate(
            Instant.now(),
            new SettlementTerms(
                UUID.randomUUID(), CurrencyCode.of("USD"), "EVT-UTC", LocalTime.of(23, 59), 0),
            new BusinessCalendar("EVT-UTC", ZoneOffset.UTC, Set.of()));
    settlementJob =
        settlementJobs.launch(
            "SIM-A",
            LedgerId.of(ledgerId),
            CurrencyCode.of("USD"),
            settlementDate,
            TestPrincipals.SYSTEM);
    settlementRelaunch =
        settlementJobs.launch(
            "SIM-A",
            LedgerId.of(ledgerId),
            CurrencyCode.of("USD"),
            settlementDate,
            TestPrincipals.SYSTEM);
  }

  @Test
  void everyOutboxEventOfTheLedgerIsOnItsTopicKeyedByItsAggregate() throws SQLException {
    List<OutboxRow> rows = outboxRows(f.ledger().ledgerId());
    assertThat(rows)
        .extracting(OutboxRow::eventType)
        .contains(
            "LedgerTransactionPosted",
            "PaymentStatusChanged",
            "RefundStatusChanged",
            "FxConversionExecuted",
            "AccountingPeriodClosed",
            "SettlementBatchClosed");
    Map<String, List<Published>> byTopic = new HashMap<>();
    for (String topic : EventTopics.ALL) {
      byTopic.put(topic, readTopic(topic));
    }
    for (OutboxRow row : rows) {
      List<Published> copies =
          byTopic.get(row.topic()).stream()
              .filter(p -> row.id().toString().equals(p.headers().get("ledgerline-event-id")))
              .toList();
      assertThat(copies).as("published copies of %s", row).isNotEmpty();
      for (Published p : copies) {
        assertThat(p.key()).isEqualTo(row.partitionKey().toString());
        assertThat(p.event().getClass().getSimpleName()).isEqualTo(row.eventType());
        EventEnvelope envelope = envelope(p.event());
        assertThat(envelope.getEventId()).isEqualTo(row.id().toString());
        assertThat(envelope.getAggregateId()).isEqualTo(row.partitionKey().toString());
        assertThat(envelope.getAggregateVersion()).isEqualTo(row.aggregateVersion());
        assertThat(envelope.getLedgerId()).isEqualTo(f.ledger().ledgerId().toString());
      }
    }
  }

  @Test
  void eventMetricsAreExported() {
    awaitOutboxDrained(Duration.ofSeconds(60));
    await(
        "metrics reflect the published and consumed events",
        Duration.ofSeconds(30),
        () -> {
          String metrics = get("/actuator/prometheus", admin).text();
          return metrics.contains("ledger_outbox_backlog 0.0")
              && metrics.contains("ledger_outbox_relay_leader 1.0")
              && metrics.contains("ledger_projection_lag{projection=\"merchant-activity\"} 0.0");
        });
    String metrics = get("/actuator/prometheus", admin).text();
    assertThat(metrics)
        .contains("ledger_outbox_oldest_age_seconds")
        .contains("ledger_outbox_relay_published_total")
        .contains("ledger_outbox_relay_batch_seconds")
        .contains(
            "ledger_consumer_events_total{consumer=\"merchant-activity\",outcome=\"APPLIED\"}")
        .contains("ledger_projection_parked{projection=\"merchant-activity\"}")
        .contains("kafka_consumer_fetch_manager_records_lag");
  }

  @Test
  void everyPostedTransactionOfTheLedgerHasExactlyOneEvent() {
    long posted =
        eventsCount(
            "SELECT count(*) FROM ledger.ledger_transactions WHERE ledger_id = ? AND status ="
                + " 'POSTED'",
            f.ledger().ledgerId());
    long events =
        eventsCount(
            "SELECT count(*) FROM ledger.outbox_events o JOIN ledger.ledger_transactions t ON"
                + " t.id = o.source_id WHERE o.source_table = 'ledger_transactions' AND"
                + " t.ledger_id = ?",
            f.ledger().ledgerId());
    assertThat(posted).isGreaterThan(5);
    assertThat(events).isEqualTo(posted);
  }

  @Test
  void paymentAndRefundEventsArriveInTimelineOrderOnOnePartition() throws SQLException {
    for (UUID payment : List.of(cardPayment, walletPayment)) {
      List<UUID> timeline = timelineEventIds(payment);
      List<Published> records =
          readTopic(EventTopics.PAYMENTS).stream()
              .filter(p -> payment.toString().equals(p.key()))
              .toList();
      assertThat(records.stream().map(Published::partition).distinct()).hasSize(1);
      Set<UUID> inOffsetOrder = new LinkedHashSet<>();
      long previousOffset = -1;
      for (Published p : records) {
        assertThat(p.offset()).isGreaterThan(previousOffset);
        previousOffset = p.offset();
        inOffsetOrder.add(UUID.fromString(p.headers().get("ledgerline-event-id")));
      }
      assertThat(new ArrayList<>(inOffsetOrder)).isEqualTo(timeline);
      List<Long> versions =
          records.stream().map(p -> envelope(p.event()).getAggregateVersion()).distinct().toList();
      assertThat(versions)
          .isEqualTo(java.util.stream.LongStream.rangeClosed(1, timeline.size()).boxed().toList());
    }
    assertThat(timelineEventIds(cardPayment).size()).isGreaterThanOrEqualTo(6);
  }

  @Test
  void postedTransactionEventsBalancePerCurrency() {
    List<LedgerTransactionPosted> events =
        readTopic(EventTopics.LEDGER_TRANSACTIONS).stream()
            .map(Published::event)
            .filter(LedgerTransactionPosted.class::isInstance)
            .map(LedgerTransactionPosted.class::cast)
            .filter(e -> e.getLedgerId().equals(f.ledger().ledgerId().toString()))
            .toList();
    assertThat(events).hasSizeGreaterThan(5);
    for (LedgerTransactionPosted event : events) {
      Map<String, Long> sums =
          event.getEntries().stream()
              .collect(
                  Collectors.groupingBy(
                      PostedEntry::getCurrency,
                      Collectors.summingLong(e ->
                          "DEBIT".equals(e.getDirection())
                              ? e.getAmountMinor()
                              : -e.getAmountMinor())));
      assertThat(sums.values()).as(event.getTransactionId()).allMatch(s -> s == 0L);
      assertThat(event.getEntries()).hasSizeGreaterThanOrEqualTo(2);
    }
    assertThat(events.stream().map(LedgerTransactionPosted::getKind).distinct())
        .contains(
            "STANDARD",
            "REVERSAL",
            "HOLD_CAPTURE",
            "FX_CONVERSION",
            "PAYMENT_CAPTURE",
            "REFUND",
            "SETTLEMENT");
  }

  @Test
  void aClosedSettlementBatchIsPublishedOnceEvenWhenItsJobIsLaunchedAgain() {
    assertThat(settlementJob.status()).isEqualTo("COMPLETED");
    assertThat(settlementRelaunch.alreadyComplete()).isTrue();
    assertThat(settlementRelaunch.executionId()).isEqualTo(settlementJob.executionId());
    List<SettlementBatchClosed> closed =
        readTopic(EventTopics.SETTLEMENT).stream()
            .map(Published::event)
            .filter(SettlementBatchClosed.class::isInstance)
            .map(SettlementBatchClosed.class::cast)
            .filter(e -> e.getLedgerId().equals(f.ledger().ledgerId().toString()))
            .toList();
    assertThat(closed).hasSize(1);
    SettlementBatchClosed event = closed.getFirst();
    assertThat(event.getIntegrationCode()).isEqualTo("SIM-A");
    assertThat(event.getSettlementDate()).isEqualTo(settlementDate);
    assertThat(event.getItemCount()).isEqualTo(3);
    assertThat(event.getGrossMinor()).isZero();
    assertThat(event.getFeeMinor()).isEqualTo(100L);
    assertThat(event.getNetMinor()).isEqualTo(-100L);
    assertThat(event.getSettlementTransactionId()).isNotNull();
    assertThat(
            eventsCount(
                "SELECT count(*) FROM ledger.outbox_events WHERE event_type ="
                    + " 'SettlementBatchClosed' AND source_id = ?::uuid",
                event.getBatchId()))
        .isEqualTo(1);
  }

  static EventEnvelope envelope(SpecificRecord event) {
    return (EventEnvelope) event.get(event.getSchema().getField("envelope").pos());
  }

  record OutboxRow(
      UUID id, String topic, UUID partitionKey, String eventType, long aggregateVersion) {}

  private static List<OutboxRow> outboxRows(UUID ledgerId) throws SQLException {
    try (Connection c = connectToEventsAsOwner();
        PreparedStatement s =
            c.prepareStatement(
                "SELECT id, topic, partition_key, event_type, aggregate_version"
                    + " FROM ledger.outbox_events WHERE ledger_id = ? ORDER BY seq")) {
      s.setObject(1, ledgerId);
      List<OutboxRow> rows = new ArrayList<>();
      try (ResultSet rs = s.executeQuery()) {
        while (rs.next()) {
          rows.add(
              new OutboxRow(
                  rs.getObject(1, UUID.class),
                  rs.getString(2),
                  UUID.fromString(rs.getString(3)),
                  rs.getString(4),
                  rs.getLong(5)));
        }
      }
      return rows;
    }
  }

  private static List<UUID> timelineEventIds(UUID paymentId) throws SQLException {
    return eventsUuids(
        "SELECT o.id FROM ledger.outbox_events o JOIN ledger.payment_events e ON e.id ="
            + " o.source_id WHERE o.source_table = 'payment_events' AND e.payment_id = ?"
            + " ORDER BY e.seq",
        paymentId);
  }

  private static UUID created(Response response) {
    assertThat(response.status()).as(response.text()).isEqualTo(201);
    return id(response);
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
