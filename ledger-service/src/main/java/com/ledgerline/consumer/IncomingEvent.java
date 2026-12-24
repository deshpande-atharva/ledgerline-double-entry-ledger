package com.ledgerline.consumer;

import com.ledgerline.events.v1.EventEnvelope;
import java.util.Objects;
import java.util.UUID;
import org.apache.avro.specific.SpecificRecord;

/** A deserialized event with the Kafka position it was read from and its received bytes. */
public record IncomingEvent(
    String topic, int partition, long offset, byte[] payload, SpecificRecord event) {

  public IncomingEvent {
    Objects.requireNonNull(topic, "topic");
    Objects.requireNonNull(payload, "payload");
    Objects.requireNonNull(event, "event");
  }

  public EventEnvelope envelope() {
    return (EventEnvelope) event.get(event.getSchema().getField("envelope").pos());
  }

  public UUID eventId() {
    return UUID.fromString(envelope().getEventId());
  }

  public UUID aggregateId() {
    return UUID.fromString(envelope().getAggregateId());
  }

  public String aggregateType() {
    return envelope().getAggregateType();
  }

  public long aggregateVersion() {
    return envelope().getAggregateVersion();
  }
}
