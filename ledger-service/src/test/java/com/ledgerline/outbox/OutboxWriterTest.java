package com.ledgerline.outbox;

import static org.assertj.core.api.Assertions.assertThat;
import static org.assertj.core.api.Assertions.assertThatThrownBy;

import com.ledgerline.events.v1.EventEnvelope;
import com.ledgerline.events.v1.PaymentStatusChanged;
import com.ledgerline.shared.correlation.CorrelationContext;
import java.time.Clock;
import java.time.Instant;
import java.time.ZoneOffset;
import java.util.ArrayList;
import java.util.HashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import org.junit.jupiter.api.AfterEach;
import org.junit.jupiter.api.BeforeEach;
import org.junit.jupiter.api.Test;
import org.springframework.transaction.support.TransactionSynchronizationManager;

class OutboxWriterTest {

  private static final Instant NOW = Instant.parse("2026-12-24T12:00:00.123456789Z");
  private static final UUID LEDGER = UUID.fromString("22222222-2222-2222-2222-222222222222");

  private final InMemoryOutbox outbox = new InMemoryOutbox();
  private final OutboxWriter writer = new OutboxWriter(outbox, Clock.fixed(NOW, ZoneOffset.UTC));

  @BeforeEach
  void openTransaction() {
    TransactionSynchronizationManager.setActualTransactionActive(true);
  }

  @AfterEach
  void closeTransaction() {
    TransactionSynchronizationManager.setActualTransactionActive(false);
  }

  @Test
  void theEnvelopeDescribesTheEventItsAggregateAndItsOrigin() {
    UUID payment = UUID.randomUUID();
    UUID source = UUID.randomUUID();
    Instant occurred = Instant.parse("2026-12-24T11:59:59.987654321Z");
    UUID[] id = new UUID[1];
    CorrelationContext.run(
        "req-42",
        () ->
            id[0] =
                writer.append(
                    AggregateType.PAYMENT,
                    PaymentStatusChanged.class,
                    payment,
                    source,
                    LEDGER,
                    occurred,
                    envelope -> withEnvelope(envelope)));

    OutboxRepository.NewEvent row = outbox.rows.get(0);
    EventEnvelope envelope =
        AvroJson.decode(row.payloadJson(), PaymentStatusChanged.class).getEnvelope();
    assertThat(row.id()).isEqualTo(id[0]);
    assertThat(envelope.getEventId()).isEqualTo(id[0].toString());
    assertThat(envelope.getEventType()).isEqualTo("PaymentStatusChanged");
    assertThat(envelope.getSchemaVersion()).isEqualTo(EventTypes.SCHEMA_VERSION);
    assertThat(envelope.getAggregateType()).isEqualTo("PAYMENT");
    assertThat(envelope.getAggregateId()).isEqualTo(payment.toString());
    assertThat(envelope.getAggregateVersion()).isEqualTo(1);
    assertThat(envelope.getLedgerId()).isEqualTo(LEDGER.toString());
    assertThat(envelope.getCorrelationId()).isEqualTo("req-42");
    assertThat(envelope.getProducer()).isEqualTo("ledger-service");
    assertThat(envelope.getOccurredAt()).isEqualTo(Instant.parse("2026-12-24T11:59:59.987654Z"));
    assertThat(envelope.getRecordedAt()).isEqualTo(Instant.parse("2026-12-24T12:00:00.123456Z"));
    assertThat(row.sourceId()).isEqualTo(source);
    assertThat(row.subject()).isEqualTo("com.ledgerline.events.v1.PaymentStatusChanged");
  }

  @Test
  void versionsCountUpPerAggregateWithoutGaps() {
    UUID first = UUID.randomUUID();
    UUID second = UUID.randomUUID();
    for (UUID aggregate : List.of(first, first, second, first, second)) {
      writer.append(
          AggregateType.PAYMENT,
          PaymentStatusChanged.class,
          aggregate,
          UUID.randomUUID(),
          LEDGER,
          NOW,
          OutboxWriterTest::withEnvelope);
    }
    assertThat(versionsOf(first)).containsExactly(1L, 2L, 3L);
    assertThat(versionsOf(second)).containsExactly(1L, 2L);
  }

  @Test
  void anEventIsWrittenOnlyInsideATransactionAndOnlyWithTheGivenEnvelope() {
    TransactionSynchronizationManager.setActualTransactionActive(false);
    assertThatThrownBy(() ->
            writer.append(
                AggregateType.PAYMENT,
                PaymentStatusChanged.class,
                UUID.randomUUID(),
                UUID.randomUUID(),
                LEDGER,
                NOW,
                OutboxWriterTest::withEnvelope))
        .isInstanceOf(IllegalStateException.class);
    TransactionSynchronizationManager.setActualTransactionActive(true);
    assertThatThrownBy(() ->
            writer.append(
                AggregateType.PAYMENT,
                PaymentStatusChanged.class,
                UUID.randomUUID(),
                UUID.randomUUID(),
                LEDGER,
                NOW,
                envelope ->
                    withEnvelope(
                        EventEnvelope.newBuilder(envelope).setAggregateVersion(9).build())))
        .isInstanceOf(IllegalArgumentException.class);
    assertThat(outbox.rows).isEmpty();
  }

  @Test
  void workWithoutACorrelationIdGetsAFreshOne() {
    writer.append(
        AggregateType.PAYMENT,
        PaymentStatusChanged.class,
        UUID.randomUUID(),
        UUID.randomUUID(),
        LEDGER,
        NOW,
        OutboxWriterTest::withEnvelope);
    String correlation =
        AvroJson.decode(outbox.rows.get(0).payloadJson(), PaymentStatusChanged.class)
            .getEnvelope()
            .getCorrelationId();
    assertThat(CorrelationContext.isValid(correlation)).isTrue();
  }

  private List<Long> versionsOf(UUID aggregate) {
    return outbox.rows.stream()
        .filter(r -> r.aggregateId().equals(aggregate))
        .map(OutboxRepository.NewEvent::version)
        .toList();
  }

  private static PaymentStatusChanged withEnvelope(EventEnvelope envelope) {
    return PaymentStatusChanged.newBuilder(SampleEvents.payment()).setEnvelope(envelope).build();
  }

  private static final class InMemoryOutbox extends OutboxRepository {

    final List<NewEvent> rows = new ArrayList<>();
    final Map<UUID, Long> latest = new HashMap<>();

    InMemoryOutbox() {
      super(null);
    }

    @Override
    long nextVersion(AggregateType aggregate, UUID aggregateId) {
      return latest.getOrDefault(aggregateId, 0L) + 1;
    }

    @Override
    void insert(NewEvent e) {
      rows.add(e);
      latest.put(e.aggregateId(), e.version());
    }
  }
}
