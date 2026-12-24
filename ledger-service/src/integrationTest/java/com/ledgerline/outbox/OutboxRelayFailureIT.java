package com.ledgerline.outbox;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.TestPrincipals;
import com.ledgerline.events.EventInfrastructure;
import com.ledgerline.events.EventsIntegrationTest;
import com.ledgerline.events.v1.EventEnvelope;
import com.ledgerline.ledger.application.PostingService;
import com.ledgerline.ledger.domain.AccountId;
import com.ledgerline.ledger.domain.EntryLine;
import com.ledgerline.ledger.domain.LedgerId;
import com.ledgerline.ledger.domain.PostingCommand;
import com.ledgerline.shared.money.CurrencyCode;
import com.ledgerline.shared.money.Money;
import io.micrometer.core.instrument.MeterRegistry;
import io.micrometer.core.instrument.simple.SimpleMeterRegistry;
import java.sql.Connection;
import java.sql.Statement;
import java.time.Duration;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.CompletableFuture;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.TimeUnit;
import org.apache.avro.specific.SpecificRecord;
import org.apache.kafka.clients.producer.KafkaProducer;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.Test;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.support.TransactionTemplate;

class OutboxRelayFailureIT extends EventsIntegrationTest {

  @Autowired OutboxRelayRunner runner;
  @Autowired OutboxRepository outbox;
  @Autowired EventSettings settings;
  @Autowired JdbcClient jdbc;
  @Autowired MeterRegistry meters;
  @Autowired PostingService posting;
  @Autowired PlatformTransactionManager transactionManager;

  private final List<OutboxRelay> extraRelays = new ArrayList<>();

  @AfterEach
  void restoreRelay() {
    extraRelays.forEach(OutboxRelay::stop);
    EventInfrastructure.resumeKafka();
    EventInfrastructure.resumeRegistry();
    if (!runner.isRunning()) {
      runner.start();
    }
    awaitOutboxDrained(Duration.ofSeconds(90));
  }

  @Test
  void theApiKeepsWorkingDuringABrokerOutageAndTheBacklogDrainsAfterwards() {
    awaitOutboxDrained(Duration.ofSeconds(60));
    PaymentFixture f = fixture(100, "0.00", "500.00");
    EventInfrastructure.pauseKafka();
    List<UUID> payments = new ArrayList<>();
    try {
      for (int i = 0; i < 8; i++) {
        Response created =
            createPayment(key(), walletPayment(f.merchantId(), "5.00", f.wallet(), "AUTOMATIC"));
        assertThat(created.status()).as(created.text()).isEqualTo(201);
        payments.add(id(created));
        Response posted =
            postTransaction(
                f.ledger().ledgerId(),
                admin,
                key(),
                transfer(f.account("BANK_CASH"), f.wallet(), "1.00", "USD"));
        assertThat(posted.status()).as(posted.text()).isEqualTo(201);
      }
      sleep(Duration.ofSeconds(3));
      long unpublished =
          eventsCount(
              "SELECT count(*) FROM ledger.outbox_events WHERE ledger_id = ? AND published_at"
                  + " IS NULL",
              f.ledger().ledgerId());
      assertThat(unpublished).isGreaterThanOrEqualTo(8 * 3 + 8);
    } finally {
      EventInfrastructure.resumeKafka();
    }
    awaitOutboxDrained(Duration.ofSeconds(120));
    awaitProjectionCaughtUp(f.merchantId(), payments.size());
    assertAggregatesInVersionOrder(payments);
  }

  @Test
  void anEventCommittedAfterALaterEventWasPublishedIsStillPublished() throws Exception {
    awaitOutboxDrained(Duration.ofSeconds(60));
    LedgerFixture held = createLedger(admin, "USD");
    LedgerFixture live = createLedger(admin, "USD");
    awaitOutboxDrained(Duration.ofSeconds(60));
    CountDownLatch written = new CountDownLatch(1);
    CountDownLatch release = new CountDownLatch(1);
    TransactionTemplate transaction = new TransactionTemplate(transactionManager);
    CompletableFuture<UUID> heldTransaction =
        CompletableFuture.supplyAsync(() ->
            transaction.execute(status -> {
              UUID id =
                  posting
                      .post(
                          TestPrincipals.SYSTEM,
                          new PostingCommand(
                              LedgerId.of(held.ledgerId()),
                              "held open",
                              null,
                              List.of(
                                  EntryLine.debit(
                                      AccountId.of(held.account("BANK_CASH")),
                                      Money.of(100, CurrencyCode.of("USD"))),
                                  EntryLine.credit(
                                      AccountId.of(held.account("MERCHANT_PAYABLE")),
                                      Money.of(100, CurrencyCode.of("USD"))))))
                      .transactionId()
                      .value();
              written.countDown();
              try {
                if (!release.await(60, TimeUnit.SECONDS)) {
                  throw new IllegalStateException("never released");
                }
              } catch (InterruptedException e) {
                Thread.currentThread().interrupt();
                throw new IllegalStateException(e);
              }
              return id;
            }));
    try {
      assertThat(written.await(30, TimeUnit.SECONDS)).isTrue();
      Response posted =
          postTransaction(
              live.ledgerId(),
              admin,
              key(),
              transfer(live.account("BANK_CASH"), live.account("MERCHANT_PAYABLE"), "1.00", "USD"));
      assertThat(posted.status()).as(posted.text()).isEqualTo(201);
      UUID liveTransaction = id(posted);
      await(
          "the later event is published",
          Duration.ofSeconds(30),
          () ->
              eventsCount(
                      "SELECT count(*) FROM ledger.outbox_events WHERE source_id = ? AND"
                          + " published_at IS NOT NULL",
                      liveTransaction)
                  == 1);
      release.countDown();
      UUID heldId = heldTransaction.get(30, TimeUnit.SECONDS);
      assertThat(
              eventsCount(
                  "SELECT count(*) FROM ledger.outbox_events h, ledger.outbox_events l"
                      + " WHERE h.source_id = ? AND l.source_id = ? AND h.seq < l.seq",
                  heldId,
                  liveTransaction))
          .as("the held event has the lower seq but committed last")
          .isEqualTo(1);
      await(
          "the earlier event is published",
          Duration.ofSeconds(30),
          () ->
              eventsCount(
                      "SELECT count(*) FROM ledger.outbox_events WHERE source_id = ? AND"
                          + " published_at IS NOT NULL",
                      heldId)
                  == 1);
      List<UUID> heldEvent =
          eventsUuids("SELECT id FROM ledger.outbox_events WHERE source_id = ?", heldId);
      assertThat(copiesOnTopics(heldEvent).values()).containsExactly(1);
    } finally {
      release.countDown();
    }
  }

  @Test
  void aCrashBetweenAcknowledgementAndMarkPublishesAgainAndConsumersSkipTheCopies() {
    awaitOutboxDrained(Duration.ofSeconds(60));
    runner.stop();
    PaymentFixture f = fixture(100, "0.00", "500.00");
    List<UUID> payments = new ArrayList<>();
    for (int i = 0; i < 3; i++) {
      payments.add(
          id(createPayment(key(), walletPayment(f.merchantId(), "4.00", f.wallet(), "AUTOMATIC"))));
    }
    List<UUID> events =
        eventsUuids("SELECT id FROM ledger.outbox_events WHERE published_at IS NULL ORDER BY seq");
    assertThat(events).isNotEmpty();
    double duplicatesBefore = consumerOutcomes("DUPLICATE");

    OutboxRepository crashesBeforeMarking =
        new OutboxRepository(jdbc) {
          @Override
          int markPublished(List<UUID> ids) {
            throw new IllegalStateException("simulated crash after the acknowledgements");
          }
        };
    OutboxRelay crashing = relay(crashesBeforeMarking, new SimpleMeterRegistry());
    assertThatThrownBy(crashing::publishBatch).hasMessageContaining("simulated crash");
    crashing.stop();
    assertThat(eventsCount("SELECT count(*) FROM ledger.outbox_events WHERE published_at IS NULL"))
        .isEqualTo(events.size());

    runner.start();
    awaitOutboxDrained(Duration.ofSeconds(60));
    Map<String, Integer> copies = copiesOnTopics(events);
    assertThat(copies.values()).as("every event published twice").allMatch(n -> n == 2);
    awaitProjectionCaughtUp(f.merchantId(), payments.size());
    long paymentEvents =
        eventsCount(
            "SELECT count(*) FROM ledger.outbox_events WHERE id = ANY(?) AND topic = ?",
            events.toArray(UUID[]::new),
            EventTopics.PAYMENTS);
    await(
        "duplicates skipped",
        Duration.ofSeconds(30),
        () -> consumerOutcomes("DUPLICATE") - duplicatesBefore >= paymentEvents);
    for (UUID payment : payments) {
      long applied =
          eventsCount(
              "SELECT count(*) FROM ledger.merchant_activity a JOIN ledger.projection_state s ON"
                  + " s.active_version = a.projection_version WHERE a.payment_id = ?",
              payment);
      long timeline =
          eventsCount("SELECT count(*) FROM ledger.payment_events WHERE payment_id = ?", payment);
      assertThat(applied).isEqualTo(timeline);
    }
  }

  @Test
  void onlyTheLeaderPublishesAndAPassiveRelayTakesOverWithoutReordering() throws Exception {
    awaitOutboxDrained(Duration.ofSeconds(60));
    await("context relay leads", Duration.ofSeconds(10), () -> runner.relay().isLeader());
    SimpleMeterRegistry standbyMeters = new SimpleMeterRegistry();
    OutboxRelay standby = relay(outbox, standbyMeters);
    standby.start();

    PaymentFixture f = fixture(100, "0.00", "500.00");
    List<UUID> payments = new ArrayList<>();
    for (int i = 0; i < 4; i++) {
      payments.add(
          id(createPayment(key(), walletPayment(f.merchantId(), "3.00", f.wallet(), "AUTOMATIC"))));
    }
    awaitOutboxDrained(Duration.ofSeconds(60));
    assertThat(standby.isLeader()).isFalse();
    assertThat(published(standbyMeters)).isZero();

    runner.stop();
    await("standby leads", Duration.ofSeconds(10), standby::isLeader);
    for (int i = 0; i < 4; i++) {
      UUID payment =
          id(createPayment(key(), walletPayment(f.merchantId(), "3.00", f.wallet(), "MANUAL")));
      payments.add(payment);
      assertThat(cancel(payment, key()).status()).isIn(200, 201);
    }
    awaitOutboxDrained(Duration.ofSeconds(60));
    assertThat(published(standbyMeters)).isPositive();

    runner.start();
    try (Connection c = connectAsSuperuser(EVENTS_DATABASE);
        Statement s = c.createStatement()) {
      s.execute(
          "SELECT pg_terminate_backend(pid) FROM pg_locks WHERE locktype = 'advisory' AND granted"
              + " AND ((classid::bigint << 32) | objid::bigint) = "
              + RelayLeadership.LOCK_KEY);
    }
    for (int i = 0; i < 4; i++) {
      payments.add(
          id(createPayment(key(), walletPayment(f.merchantId(), "2.00", f.wallet(), "AUTOMATIC"))));
    }
    awaitOutboxDrained(Duration.ofSeconds(60));
    assertThat(
            eventsCount(
                "SELECT count(*) FROM pg_locks WHERE locktype = 'advisory' AND granted"
                    + " AND ((classid::bigint << 32) | objid::bigint) = ?",
                RelayLeadership.LOCK_KEY))
        .isEqualTo(1);
    assertThat(runner.relay().isLeader() && standby.isLeader()).isFalse();
    awaitProjectionCaughtUp(f.merchantId(), payments.size());
    assertAggregatesInVersionOrder(payments);
  }

  @Test
  void aRelayThatCannotReachTheRegistryPausesAndResumesWithoutLosingEvents() {
    awaitOutboxDrained(Duration.ofSeconds(60));
    runner.stop();
    double errorsBefore = relayErrors();
    EventInfrastructure.pauseRegistry();
    PaymentFixture f;
    UUID payment;
    try {
      runner.start();
      f = fixture(100, "0.00", "500.00");
      payment =
          id(createPayment(key(), walletPayment(f.merchantId(), "6.00", f.wallet(), "AUTOMATIC")));
      await(
          "a failed publication attempt",
          Duration.ofSeconds(60),
          () -> relayErrors() > errorsBefore);
      assertThat(
              eventsCount(
                  "SELECT count(*) FROM ledger.outbox_events WHERE ledger_id = ? AND published_at"
                      + " IS NOT NULL",
                  f.ledger().ledgerId()))
          .isZero();
    } finally {
      EventInfrastructure.resumeRegistry();
    }
    awaitOutboxDrained(Duration.ofSeconds(90));
    awaitProjectionCaughtUp(f.merchantId(), 1);
    assertAggregatesInVersionOrder(List.of(payment));
  }

  private OutboxRelay relay(OutboxRepository repository, MeterRegistry registry) {
    OutboxRelay relay =
        new OutboxRelay(
            repository,
            new RelayLeadership(containerJdbcUrl(EVENTS_DATABASE), APP_USER, APP_PASSWORD),
            () -> new KafkaProducer<>(EventsConfiguration.producerProperties(settings)),
            topics::ensureTopics,
            settings,
            registry);
    extraRelays.add(relay);
    return relay;
  }

  private void assertAggregatesInVersionOrder(List<UUID> payments) {
    Map<String, List<Long>> versions = new HashMap<>();
    Map<String, java.util.Set<String>> seen = new HashMap<>();
    for (Published p : readTopic(EventTopics.PAYMENTS)) {
      if (p.event() == null || !payments.contains(UUID.fromString(p.key()))) {
        continue;
      }
      EventEnvelope envelope = envelope(p.event());
      if (seen.computeIfAbsent(p.key(), k -> new java.util.HashSet<>())
          .add(envelope.getEventId())) {
        versions
            .computeIfAbsent(p.key(), k -> new ArrayList<>())
            .add(envelope.getAggregateVersion());
      }
    }
    assertThat(versions.keySet()).hasSize(payments.size());
    versions.forEach((payment, list) ->
        assertThat(list)
            .as("first copies of payment %s in offset order", payment)
            .isEqualTo(java.util.stream.LongStream.rangeClosed(1, list.size()).boxed().toList()));
  }

  private Map<String, Integer> copiesOnTopics(List<UUID> events) {
    Map<String, Integer> copies = new LinkedHashMap<>();
    events.forEach(e -> copies.put(e.toString(), 0));
    for (String topic : EventTopics.ALL) {
      for (Published p : readTopic(topic)) {
        copies.computeIfPresent(p.headers().get("ledgerline-event-id"), (k, n) -> n + 1);
      }
    }
    return copies;
  }

  private static EventEnvelope envelope(SpecificRecord event) {
    return (EventEnvelope) event.get(event.getSchema().getField("envelope").pos());
  }

  private double consumerOutcomes(String outcome) {
    return meters.find("ledger.consumer.events").tag("outcome", outcome).counters().stream()
        .mapToDouble(c -> c.count())
        .sum();
  }

  private double relayErrors() {
    return meters.find("ledger.outbox.relay.errors").counters().stream()
        .mapToDouble(c -> c.count())
        .sum();
  }

  private static double published(SimpleMeterRegistry registry) {
    return registry.find("ledger.outbox.relay.published").counters().stream()
        .mapToDouble(c -> c.count())
        .sum();
  }

  private static void sleep(Duration d) {
    try {
      Thread.sleep(d);
    } catch (InterruptedException e) {
      Thread.currentThread().interrupt();
      throw new AssertionError(e);
    }
  }

  private static String key() {
    return UUID.randomUUID().toString();
  }
}
