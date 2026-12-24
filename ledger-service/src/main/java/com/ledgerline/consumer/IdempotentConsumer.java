package com.ledgerline.consumer;

import io.micrometer.core.instrument.MeterRegistry;
import org.springframework.stereotype.Component;
import org.springframework.transaction.PlatformTransactionManager;
import org.springframework.transaction.TransactionDefinition;
import org.springframework.transaction.support.TransactionTemplate;

/**
 * Applies received events at most once and in aggregate version order. Each event is handled in one
 * database transaction: the inbox row, the effect and the consumer's position commit together, so a
 * redelivery after a crash finds the inbox row and has no second effect. The caller acknowledges
 * the Kafka offset only after this method returns.
 *
 * <p>Events of one aggregate are handled one at a time per consumer, under a transaction-level
 * advisory lock, so two instances that both hold a record of the aggregate during a rebalance
 * cannot interleave. Versions start at 1 and have no gaps. An event whose version is the next one
 * is applied, and then any parked successors are applied in turn. An event ahead of a missing
 * version is parked; one at or below the applied version is recorded and skipped.
 */
@Component
public class IdempotentConsumer {

  private final ConsumerRepository repository;
  private final EventDeserializer deserializer;
  private final TransactionTemplate transactions;
  private final MeterRegistry registry;

  IdempotentConsumer(
      ConsumerRepository repository,
      EventDeserializer deserializer,
      PlatformTransactionManager transactionManager,
      MeterRegistry registry) {
    this.repository = repository;
    this.deserializer = deserializer;
    this.registry = registry;
    this.transactions = new TransactionTemplate(transactionManager);
    this.transactions.setIsolationLevel(TransactionDefinition.ISOLATION_READ_COMMITTED);
  }

  public ConsumeOutcome consume(EventHandler handler, IncomingEvent event) {
    ConsumeOutcome outcome = transactions.execute(status -> handle(handler, event));
    registry
        .counter(
            "ledger.consumer.events", "consumer", metricName(handler), "outcome", outcome.name())
        .increment();
    return outcome;
  }

  private ConsumeOutcome handle(EventHandler handler, IncomingEvent event) {
    String consumer = handler.consumerName();
    repository.lockAggregate(consumer, event.aggregateType(), event.aggregateId());
    if (repository.known(consumer, event.eventId())) {
      return ConsumeOutcome.DUPLICATE;
    }
    long applied = repository.lockPosition(consumer, event.aggregateType(), event.aggregateId());
    long version = event.aggregateVersion();
    if (version <= applied) {
      repository.insertConsumed(consumer, event);
      return ConsumeOutcome.STALE;
    }
    if (version > applied + 1) {
      repository.park(consumer, event);
      return ConsumeOutcome.PARKED;
    }
    if (!repository.insertConsumed(consumer, event)) {
      return ConsumeOutcome.DUPLICATE;
    }
    handler.apply(event);
    long position = version;
    while (true) {
      var next =
          repository.takeParked(consumer, event.aggregateType(), event.aggregateId(), position + 1);
      if (next.isEmpty()) {
        break;
      }
      ConsumerRepository.Parked parked = next.get();
      IncomingEvent unparked =
          new IncomingEvent(
              parked.topic(),
              parked.partition(),
              parked.offset(),
              parked.payload(),
              deserializer.read(parked.topic(), parked.payload()));
      repository.insertConsumed(consumer, unparked);
      handler.apply(unparked);
      position++;
    }
    repository.advance(consumer, event.aggregateType(), event.aggregateId(), position);
    return ConsumeOutcome.APPLIED;
  }

  private static String metricName(EventHandler handler) {
    return handler.consumerName().replaceAll("-v[0-9]+$", "");
  }
}
