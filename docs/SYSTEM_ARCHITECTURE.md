# System Architecture

## Overview

Ledgerline is a **modular monolith**: one Spring Boot service (`ledger-service`) whose internal
modules have explicit boundaries, backed by one PostgreSQL database that is the system of record.
Two more deployables are planned: a simulator that generates processor events and settlement
files, and a React/TypeScript UI for investigating reconciliation breaks.

Kafka carries simulated inbound processor events and outbound ledger events. Outbound events are
published through a transactional outbox, so publishing never runs ahead of, or behind, the
database commit that caused it.

The reasons for this shape are recorded in [ADR-0001](adr/0001-modular-monolith.md) and
[ADR-0002](adr/0002-postgresql-system-of-record.md).

## Context

```mermaid
flowchart LR
    client["API clients<br/>(platform services, operators)"]
    ui["Breaks UI<br/>(planned)"]
    sim["Simulator<br/>(planned)"]

    subgraph svc["ledger-service (modular monolith)"]
        api["api"]
        core["posting / holds / periods"]
        settle["settlement"]
        ingest["ingestion"]
        recon["reconciliation"]
        outbox["outbox"]
        verifier["verifier"]
    end

    pg[("PostgreSQL<br/>system of record")]
    kafka[["Kafka<br/>(planned)"]]
    files[/"Payout CSV and<br/>camt.053 files"/]

    client -->|REST| api
    ui -->|REST| api
    api --> core
    api --> recon
    sim -->|processor events| kafka
    kafka -->|consume| ingest
    sim -->|generates| files
    files -->|upload / import| ingest
    core --> pg
    settle --> pg
    ingest --> pg
    recon --> pg
    verifier --> pg
    outbox -->|relay| kafka
    outbox --> pg
```

## Modules

Module boundaries will be enforced with ArchUnit tests once the first domain code exists.
Modules communicate through explicit Java interfaces in-process; no module reads another
module's tables directly.

| Module | Responsibility |
|---|---|
| `posting` | Accounts, chart of accounts, balanced transaction posting, balance materialization, idempotency for posting. |
| `holds` | Authorization holds on wallet accounts: authorize, capture, release, void, expire. |
| `periods` | Accounting periods, value dating rules, period close. |
| `ingestion` | Consuming processor events from Kafka (with inbox dedupe); importing payout CSV files and camt.053-subset statements with validation. |
| `outbox` | Transactional outbox table and the relay that publishes to Kafka. |
| `settlement` | End-of-day settlement batches, cutoffs, expected-settlement items. |
| `reconciliation` | Multi-pass matching of statement lines and payout items against expected settlement items; break creation, classification and lifecycle. |
| `verifier` | Independent checks of invariants: trial balance, balance drift, orphaned or double-matched items. |
| `api` | REST controllers, request validation, error mapping, idempotency-key handling at the edge. |
| `security` | Authentication and scope-based authorization for API clients. |
| `audit` | Recording the principal, time and reason for every state change. |

## Data flow

1. **Posting.** A client submits a transaction with an idempotency key. The `api` module
   validates the request and calls `posting`, which locks the affected account balance rows in a
   deterministic order, validates balance and constraints, inserts the transaction and entries,
   updates materialized balances, records the idempotency result and writes an outbox event, all
   in one database transaction ([ADR-0005](adr/0005-ordered-pessimistic-locking.md)).
2. **Holds.** A wallet authorization creates a hold and a pending entry that reduces the
   available balance. Capture posts entries for the captured amount; release or expiry discards
   the remainder. Each step is idempotent.
3. **Processor events.** The simulator publishes authorization, capture and refund events to
   Kafka. `ingestion` consumes them, records each event id in an inbox table in the same
   transaction as its ledger effect, and tolerates duplicates and reordering
   ([ADR-0006](adr/0006-transactional-outbox-and-inbox.md)).
4. **Settlement.** At cutoff, `settlement` groups eligible ledger activity into a batch and
   produces expected-settlement items: what the processor should pay out and what the bank
   statement should show.
5. **Ingestion of external files.** Payout CSV files and camt.053-subset statements are
   validated and stored as immutable imported lines.
6. **Reconciliation.** `reconciliation` matches imported lines against expected items in
   ordered passes (exact reference, then amount and date tolerance, then many-to-one), recording
   the rule and evidence for each match. Anything left over becomes exactly one classified break.
7. **Resolution.** An operator resolves a break by late match, write-off or adjustment. Manual
   adjustments require a second approver; the resulting correction is a new linked transaction.
8. **Verification.** `verifier` re-derives balances and totals from the journal and reports any
   drift.

## Persistence

- PostgreSQL 18, schema `ledger`, migrations managed by Flyway.
- Two roles: `ledgerline_owner` owns the schema and runs migrations; `ledgerline_app` is the
  runtime role, with `SELECT` and `INSERT` on owner-created tables by default and no DDL.
  `UPDATE` and `DELETE` are granted per table in migrations only where a mutable table is
  justified; journal entries never receive them.
- Data access uses Spring JDBC (`JdbcClient`) with explicit SQL
  ([ADR-0003](adr/0003-spring-jdbc-over-jpa.md)).
- Money is stored as `bigint` minor units with an ISO 4217 currency code
  ([ADR-0004](adr/0004-integer-minor-units.md)).

## Current state

Only the service skeleton exists: application entry point, a startup check of the runtime
database role, the baseline migration, and the Actuator `health` and `info` endpoints. None of
the modules above contain code yet.
