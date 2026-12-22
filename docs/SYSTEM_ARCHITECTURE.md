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

## Code structure

The ledger core is the first implemented module. Package dependencies are enforced by ArchUnit
tests (`ModuleBoundaryTest`).

| Package | Contents | May depend on |
|---|---|---|
| `com.ledgerline.shared.money` | `Money`, `CurrencyCode`, `CurrencyUnit`, overflow-checked arithmetic, exponent-aware parsing | JDK only |
| `com.ledgerline.ledger.domain` | Accounts, entries, balance sums and formulas, posting validation and planning, chart-of-accounts template | JDK, `shared.money` |
| `com.ledgerline.ledger.application` | `PostingService`, `BalanceService`, `LedgerSetupService`; transaction boundaries | domain, persistence, Spring |
| `com.ledgerline.ledger.persistence` | `JdbcClient` repositories, lock query, mapping of database rejections to ledger errors | domain, Spring JDBC, PostgreSQL driver |
| `com.ledgerline.config` | Application configuration (clock, startup role check) | anything; nothing in `ledger` or `shared` depends on it |

Only `ledger.application` uses `ledger.persistence`, only persistence uses the PostgreSQL driver,
and there are no package cycles. There is no HTTP API for the ledger yet.

## Ledger schema

All tables live in schema `ledger` and are created by migrations V2 to V4.

```mermaid
erDiagram
    currencies ||--o{ ledgers : "default currency"
    currencies ||--o{ accounts : "currency"
    ledgers ||--o{ accounts : "contains"
    ledgers ||--o{ ledger_transactions : "contains"
    accounts ||--|| account_balances : "materialized balance"
    accounts ||--o{ entries : "(id, ledger_id, currency)"
    ledger_transactions ||--|{ entries : "(id, ledger_id, effective_at)"

    currencies {
        char3 code PK
        smallint minor_unit_exponent
        text name
    }
    ledgers {
        uuid id PK
        text name
        char3 default_currency FK
        timestamptz created_at
    }
    accounts {
        uuid id PK
        uuid ledger_id FK
        text code "unique per ledger"
        text name
        text type "ASSET LIABILITY EQUITY REVENUE EXPENSE"
        text normal_balance "DEBIT CREDIT"
        char3 currency FK
        boolean allow_negative
        timestamptz created_at
    }
    ledger_transactions {
        uuid id PK
        uuid ledger_id FK
        text status "PENDING POSTED ARCHIVED"
        text description
        timestamptz effective_at
        timestamptz created_at
        bigint booking_seq "identity, unique"
    }
    entries {
        uuid id PK
        uuid transaction_id FK
        uuid ledger_id FK
        uuid account_id FK
        char3 currency FK
        text direction "DEBIT CREDIT"
        bigint amount_minor "greater than 0"
        text status "PENDING POSTED DISCARDED"
        timestamptz effective_at
        bigint account_version "unique per account"
        timestamptz created_at
    }
    account_balances {
        uuid account_id PK
        text normal_balance FK
        boolean allow_negative FK
        bigint posted_debits
        bigint posted_credits
        bigint pending_debits
        bigint pending_credits
        bigint version
        timestamptz updated_at
    }
```

Key constraints:

- `accounts` has two composite unique keys used only as foreign-key targets:
  `(id, ledger_id, currency)` for entries and `(id, normal_balance, allow_negative)` for balances.
- `entries (account_id, ledger_id, currency)` references accounts, so an entry can only book to an
  account of the same ledger and currency (INV-14 and ledger isolation, declaratively).
- `entries (transaction_id, ledger_id, effective_at)` references
  `ledger_transactions (id, ledger_id, effective_at)`, so an entry carries its transaction's ledger
  and effective time.
- `entries (account_id, account_version)` is unique: each balance version is produced by at most
  one entry.
- `account_balances` sums are non-negative, and `account_balances_available_non_negative` rejects
  a negative available balance on an account that does not allow it.
- Status columns include `PENDING`, `DISCARDED` and `ARCHIVED` for holds. Only `POSTED` is written
  by the application today.

### Indexes

| Index | Serves |
|---|---|
| `entries_account_version_key (account_id, account_version)` (unique) | `asOfVersion` range sums; per-account version uniqueness; the account foreign key |
| `entries_account_effective_idx (account_id, effective_at)` | `asOfEffective` range sums |
| `entries_transaction_id_idx (transaction_id)` | the per-transaction balance check in the deferred trigger; the transaction foreign key |
| `accounts_ledger_code_key (ledger_id, code)` (unique) | account lookup by ledger; the ledger foreign key |
| `ledger_transactions_id_ledger_effective_key` (unique) | target of the entries foreign key |
| `account_balances` primary key | the lock query |

`trialBalance` and `balanceDrift` scan a ledger's entries; they are verification queries and do not
get a dedicated index, to avoid write cost on every posting.

### Database enforcement

These rules hold for every writer, including the schema owner, because they are triggers and
constraints rather than privileges.

| Rule | Mechanism | Error |
|---|---|---|
| Each transaction has a debit and a credit | Deferred constraint trigger `entries_transaction_balanced` | `LL001` |
| POSTED and PENDING entries each net to zero per currency | Same trigger, at commit | `LL002` |
| A transaction has at least two entries | Deferred constraint trigger `ledger_transactions_has_entries` | `LL003` |
| Entries are never deleted | Trigger `entries_immutable` | `LL010` |
| Entries change only `PENDING -> DISCARDED`, nothing else | Trigger `entries_immutable` | `LL011` |
| No `TRUNCATE` of entries or transactions | Statement triggers | `LL012` |
| Transactions change only `PENDING -> POSTED` or `PENDING -> ARCHIVED` | Trigger `ledger_transactions_immutable` | `LL020` |
| Transactions are never deleted | Trigger `ledger_transactions_immutable` | `LL021` |
| Entry currency and ledger match the account | Foreign key `entries_account_fk` | `23503` |
| No negative available balance on no-negative accounts | Check `account_balances_available_non_negative` | `23514` |

The schema owner could still drop or disable these triggers; the owner role is used only by
migrations, and the runtime role cannot do either.

### Runtime privileges

Each migration revokes everything from the runtime role and grants exactly what it needs:

| Table | `ledgerline_app` |
|---|---|
| `currencies` | `SELECT` |
| `ledgers`, `accounts`, `ledger_transactions`, `entries` | `SELECT, INSERT` |
| `account_balances` | `SELECT, INSERT, UPDATE` |
| `flyway_schema_history` | `SELECT` |

## Posting sequence

`PostingService.post` runs in one transaction at `READ COMMITTED`:

1. Load the ledger and the referenced accounts; validate the command (`PostingRules.validate`).
2. Lock the balance rows of all referenced accounts with one
   `SELECT ... ORDER BY account_id FOR UPDATE` ([ADR-0005](adr/0005-ordered-pessimistic-locking.md)).
3. Compute new sums and versions from the locked rows, and reject if a no-negative account would
   go below zero (`PostingRules.plan`).
4. Insert the transaction (status `POSTED`) and its entries, each with the account version it
   produces.
5. Update each locked balance row, conditional on the locked version
   ([ADR-0008](adr/0008-application-maintained-balances.md)).
6. `SET CONSTRAINTS ALL IMMEDIATE`, so the deferred balance triggers run inside the method and a
   violation is translated into a ledger error rather than surfacing from the commit.

Known database rejections (`LL001` to `LL003`, the no-negative check, duplicate account codes)
are translated to ledger error codes; anything else propagates unchanged.

## Current state

Implemented: the ledger core described above, as a service-layer capability with no HTTP API;
the startup check of the runtime database role; and the Actuator `health` (overall status only)
and `info` endpoints. The other modules listed above contain no code yet.
