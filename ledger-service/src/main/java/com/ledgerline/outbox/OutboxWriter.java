package com.ledgerline.outbox;

import com.ledgerline.events.v1.EventEnvelope;
import com.ledgerline.shared.correlation.CorrelationContext;
import java.time.Clock;
import java.time.Instant;
import java.time.temporal.ChronoUnit;
import java.util.UUID;
import java.util.function.Function;
import org.apache.avro.specific.SpecificRecord;
import org.springframework.stereotype.Component;
import org.springframework.transaction.support.TransactionSynchronizationManager;

/**
 * Appends events to the transactional outbox. It must be called inside the database transaction
 * that records the fact, after the fact's row is written, with the aggregate's row lock held when
 * the aggregate has more than one event: versions are allocated as the next number after the
 * aggregate's latest outbox row, so they follow commit order and have no gaps.
 */
@Component
public class OutboxWriter {

  static final String PRODUCER = "ledger-service";

  private final OutboxRepository repository;
  private final Clock clock;

  OutboxWriter(OutboxRepository repository, Clock clock) {
    this.repository = repository;
    this.clock = clock;
  }

  /**
   * Writes one event of type {@code type} for {@code aggregate}, describing the fact {@code
   * sourceId} of the aggregate's source table. {@code event} builds the event from its envelope.
   *
   * @return the event id
   */
  public <T extends SpecificRecord> UUID append(
      AggregateType aggregate,
      Class<T> type,
      UUID aggregateId,
      UUID sourceId,
      UUID ledgerId,
      Instant occurredAt,
      Function<EventEnvelope, T> event) {
    if (!TransactionSynchronizationManager.isActualTransactionActive()) {
      throw new IllegalStateException("outbox events are written inside the fact's transaction");
    }
    UUID eventId = UUID.randomUUID();
    long version = repository.nextVersion(aggregate, aggregateId);
    EventEnvelope envelope =
        EventEnvelope.newBuilder()
            .setEventId(eventId.toString())
            .setEventType(type.getSimpleName())
            .setSchemaVersion(EventTypes.SCHEMA_VERSION)
            .setOccurredAt(occurredAt.truncatedTo(ChronoUnit.MICROS))
            .setRecordedAt(clock.instant().truncatedTo(ChronoUnit.MICROS))
            .setAggregateType(aggregate.name())
            .setAggregateId(aggregateId.toString())
            .setAggregateVersion(version)
            .setLedgerId(ledgerId.toString())
            .setCorrelationId(CorrelationContext.currentOrNew())
            .setProducer(PRODUCER)
            .build();
    T built = event.apply(envelope);
    if (!type.isInstance(built)
        || built.get(built.getSchema().getField("envelope").pos()) != envelope) {
      throw new IllegalArgumentException(
          "the event must be a " + type + " with the given envelope");
    }
    repository.insert(
        new OutboxRepository.NewEvent(
            eventId,
            aggregate,
            aggregateId,
            version,
            ledgerId,
            sourceId,
            type.getSimpleName(),
            EventTypes.subject(type),
            AvroJson.encode(built)));
    return eventId;
  }
}
