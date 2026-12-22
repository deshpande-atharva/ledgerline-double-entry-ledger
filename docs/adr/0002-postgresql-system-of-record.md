# ADR-0002: PostgreSQL as system of record with database-enforced invariants

- Status: Accepted
- Date: 2026-12-22

## Context

The ledger must never lose or duplicate an acknowledged effect, and its core invariants (balanced
transactions, immutable entries, no-negative accounts, idempotency) must hold even if application
code has a defect or someone writes to the database outside the service. Kafka is used for event
transport, but an event log alone does not give the transactional checks and ad-hoc queries that
reconciliation and audit need.

## Options

1. **PostgreSQL as the only system of record**, with invariants enforced in both application code
   and the database (constraints, triggers, privileges).
2. **Event-sourced ledger on Kafka**, with PostgreSQL as a read model.
3. **PostgreSQL with invariants enforced only in application code.**
4. **A purpose-built ledger database** (for example TigerBeetle).

## Decision

Option 1. PostgreSQL is the system of record. Kafka carries notifications and inbound events but
is never the authority for a balance. Invariants are enforced in the database wherever practical:

- deferred constraint triggers for per-transaction balance (INV-01);
- privileges that deny `UPDATE`/`DELETE` on entries to the runtime role (INV-02);
- unique constraints for idempotency keys, inbox event ids and reversal links (INV-05, INV-08,
  INV-09);
- check constraints and composite foreign keys for currency and no-negative rules (INV-04,
  INV-14).

Migrations run as an owner role; the application runs as a separate least-privilege role.

## Consequences

- Defence in depth: a bug in the service cannot commit an unbalanced transaction or rewrite
  history.
- Invariant logic exists in two places (Java and SQL) and must be kept consistent; both are
  tested.
- Triggers and constraints add write cost, which must be measured (see ADR-0005).
- Throughput is bounded by a single PostgreSQL primary.

## Revisit when

- Measured posting throughput on realistic hardware falls short of requirements after
  optimisation.
- Trigger cost dominates posting latency in benchmarks.
