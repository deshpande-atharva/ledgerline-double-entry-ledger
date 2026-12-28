# ADR-0006: Transactional outbox and inbox dedupe for effectively-once processing

- Status: Accepted (2026-12-24). Outbound events and the consumer inbox are implemented as
  described in ADR-0024 to ADR-0027 and validated by failure-injection tests. Inbound processor
  events arrive as signed HTTP callbacks through a durable inbox (ADR-0022) rather than from
  Kafka.
- Date: 2026-12-22

## Context

Ledgerline publishes events (transaction posted, settlement produced) and consumes simulated
processor events from Kafka. Writing to PostgreSQL and to Kafka cannot be done in one atomic
operation. A crash between the two would either lose an event or publish one for a change that
was rolled back. Kafka delivers at least once, so consumers will see duplicates, and events can
arrive out of order.

## Options

1. **Dual write**: commit to the database, then publish to Kafka.
2. **Transactional outbox and inbox**: write outbound events to an outbox table in the same
   database transaction as the change and relay them to Kafka afterwards; record each consumed
   event id in an inbox table in the same transaction as its effect.
3. **Change data capture** (for example Debezium) from the journal tables.
4. **Kafka transactions** for exactly-once processing.

## Decision

Option 2.

- Outbound: an outbox row is inserted in the same transaction as the ledger change. A relay
  publishes unpublished rows in order and marks them published. Publication is at least once.
- Inbound: each consumed event's id is inserted into an inbox table with a unique constraint in
  the same transaction as its ledger effect. A duplicate fails the unique constraint and is
  skipped, so the effect is applied at most once (INV-09).
- Reordering is handled in the domain: for example, a capture that arrives before its
  authorization is parked until the authorization arrives.

## Consequences

- No lost or phantom events, without distributed transactions.
- Events are delayed by the relay interval; consumers must be idempotent anyway.
- The outbox and inbox tables need retention and cleanup.
- Kafka transactions do not cover the PostgreSQL write, so they would not solve the dual-write
  problem on their own. CDC removes the relay code but adds an operational component.

## Validation plan

Failure-injection tests that kill the relay and the consumer between commit and publish or
acknowledgement, duplicate and reorder deliveries, and then verify that every committed change is
published at least once and every event's effect is applied at most once (INV-09).

## Revisit when

- Relay latency or outbox table growth becomes an operational problem, which would favour CDC.
