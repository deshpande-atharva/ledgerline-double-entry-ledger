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

Module boundaries of the implemented modules are enforced with ArchUnit tests
(`ModuleBoundaryTest`). Modules communicate through explicit Java interfaces in-process.

### Table ownership and read-only views

Every table belongs to exactly one module, and a module's code never reads another module's tables
directly. When a module needs another module's data inside a query (for example to join it in one
SQL statement, or to re-check it in a database trigger), the owning module publishes a read-only
view: created by the owning module's migration, granted SELECT to the runtime role, documented
here, and changed only together with its consumers. The view is the contract; the tables behind it
stay private to their module.

`TableOwnershipTest` enforces the rule for Java code: it declares the owner of every table created
by a migration (a new table without an owner fails the test) and scans the SQL in each module's
sources for references to tables of other modules. It has no accepted exceptions: the settlement
job's reader and the payments and settlement verifier queries, which read raw ledger and payment
tables when the rule was introduced, read them through views since `V30`.

Published views:

| View | Owner | Read by |
|---|---|---|
| `transaction_entries_view`, `account_balances_view` | ledger | payouts |
| `ledger_transactions_view`, `entries_view`, `holds_view`, `accounts_view` | ledger | payments and settlement verifier queries, settlement reader |
| `merchants_view`, `merchant_payable_movements_view` | payments | payouts |
| `payment_intents_view`, `payment_refunds_view`, `processors_view`, `processor_integrations_view` | payments | settlement reader and verifier queries |
| `settled_items_view`, `business_calendars_view`, `calendar_holidays_view` | settlement | payouts |
| `settlement_batches_view`, `settlement_items_view` | settlement | reconciliation |
| `processor_operation_keys_view` | payments | reconciliation |
| `payouts_view`, `payout_files_view` | payouts | reconciliation |
| `settlement_deposits_view`, `cleared_payouts_view`, `reconciliation_settings_view` | reconciliation | payouts (eligibility, in-transit check) |

The `V30` views project one table each, so the planner inlines them; `EXPLAIN` of the settlement
reader and the verifier queries showed the same plan nodes as over the tables.

An accepted exception would be checked to still be needed, so a removed read also leaves the list.
The scan sees SQL written as literal text; a table name assembled from string fragments would escape
it, and repositories therefore write SQL as literal text blocks. Database triggers and functions in
migrations are not scanned; triggers added from now on read other modules' data through the same
views.

Holds and accounting periods are implemented inside the ledger module (`com.ledgerline.ledger`)
rather than as separate `holds` and `periods` modules: a hold is a pair of ledger transactions plus
a row whose consistency with them is checked by database triggers, and the period rule is enforced
by a trigger on ledger transactions, so both share the ledger's tables and transaction boundaries.
They can be split out once they have behaviour of their own that does not need the ledger's
tables. FX conversion lives there for the same reason: its record is checked against its
transaction's entries at commit. This placement is accepted as is: the layered packages inside the
module (`domain`, `application`, `persistence`) already have ArchUnit rules, and the API reaches
them only through `ledger.application`.

| Module | Responsibility |
|---|---|
| `posting` | Accounts, chart of accounts, balanced transaction posting, balance materialization, idempotency for posting. |
| `holds` | Authorization holds on wallet accounts: authorize, capture, release, void, expire. |
| `periods` | Accounting periods, value dating rules, period close. |
| `ingestion` | Importing payout CSV files and camt.053-subset statements with validation. Processor events arrive as signed HTTP callbacks handled by `payments`. |
| `outbox` | Transactional outbox: `OutboxWriter` (the only writer of events), the single-leader relay that publishes to Kafka, topic provisioning, schema registration and backlog metrics. Implemented. |
| `consumer` | Idempotent consumer framework: inbox in the effect's transaction, acknowledgement after commit, version parking, retries, dead-letter topics and replay. Implemented. |
| `activity` | Merchant activity projection built from payment events, with rebuild and a health report. Implemented. |
| `settlement` | Business calendars, settlement terms and processor fee schedules; Spring Batch jobs assigning captured and refunded card items to settlement batches and posting each batch at close; settlement verifier queries. Implemented. |
| `payouts` | Merchant payout settings, eligibility of payable items, Spring Batch jobs assembling payouts and writing deterministic instruction files, payout outcomes and cancellation, payout verifier queries. Implemented. |
| `reconciliation` | Multi-pass matching of statement lines and payout items against expected settlement items; break creation, classification and lifecycle. |
| `verifier` | Independent checks of invariants: trial balance, balance drift, orphaned or double-matched items. |
| `api` | REST controllers, request validation, error mapping, idempotency-key handling at the edge. |
| `security` | Authentication and scope-based authorization for API clients. |
| `audit` | Recording the principal, time and reason for every state change. |
| `payments` | Merchants, processors, payment intents and attempts; processor calls outside database transactions; resolution of unknown outcomes; routing with a circuit breaker; fees at capture. Implemented. |
| `webhooks` | Merchant webhook endpoints with encrypted signing secrets, fan-out of payment events into durable deliveries, signed dispatch with leases, retries and auto-disable, SSRF protection. Implemented. |

## Data flow

1. **Posting.** A client submits a transaction with an idempotency key. The `api` module
   validates the request and calls `posting`, which locks the affected account balance rows in a
   deterministic order, validates balance and constraints, inserts the transaction and entries,
   updates materialized balances, records the idempotency result and writes an outbox event, all
   in one database transaction ([ADR-0005](adr/0005-ordered-pessimistic-locking.md)).
2. **Holds.** A wallet authorization creates a hold and a pending entry that reduces the
   available balance. Capture posts entries for the captured amount; release or expiry discards
   the remainder. Each step is idempotent.
3. **Processor events.** The simulator sends signed callbacks over HTTP; `payments` records each
   in a durable inbox and applies it through the same outcome logic as an inquiry
   ([ADR-0022](adr/0022-processor-callback-inbox.md)).
4. **Events.** Each published fact (posted transaction, payment or refund transition, FX
   conversion, period close) writes an outbox row in its own transaction. The relay publishes the
   rows to Kafka; consumers such as the merchant activity projection apply them idempotently
   ([Event backbone](#event-backbone)).
5. **Settlement.** At cutoff, `settlement` groups eligible ledger activity into a batch and
   produces expected-settlement items: what the processor should pay out and what the bank
   statement should show.
6. **Ingestion of external files.** Payout CSV files and camt.053-subset statements are
   validated and stored as immutable imported lines.
7. **Reconciliation.** `reconciliation` matches imported lines against expected items in
   ordered passes (exact reference, then amount and date tolerance, then many-to-one), recording
   the rule and evidence for each match. Anything left over becomes exactly one classified break.
8. **Resolution.** An operator resolves a break by late match, write-off or adjustment. Manual
   adjustments require a second approver; the resulting correction is a new linked transaction.
9. **Verification.** `verifier` re-derives balances and totals from the journal and reports any
   drift.

## Persistence

- PostgreSQL 18, schema `ledger`, migrations managed by Flyway.
- Two roles: `ledgerline_owner` owns the schema and runs migrations; `ledgerline_app` is the
  runtime role, with `SELECT` and `INSERT` on owner-created tables by default and no DDL.
  `UPDATE` is granted per column in migrations only where a mutable column is justified, and
  `DELETE` is granted nowhere; journal entries never receive either.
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
| `com.ledgerline.api` | REST controllers, request and response records, JSON strictness, problem-details mapping, request size limit, OpenAPI configuration | `ledger.application`, `ledger.domain`, `security`, `verification`; never `ledger.persistence` or JDBC |
| `com.ledgerline.security` | API key issuance, token parsing and hashing, the authentication filter, route authorization, the bootstrap runner | `ledger.domain` value types, Spring Security, Spring JDBC (its own `api_keys` table); not `api`, `verification` or the ledger's application and persistence layers |
| `com.ledgerline.verification` | `VerificationService`, invariant checks, run history, scheduler, violation gauge | `ledger.application`, `ledger.domain`, Spring JDBC (its own `verification_runs` table); not `api`, `security` or `ledger.persistence` |
| `com.ledgerline.payments.domain` | Payment, attempt and status types, transition table, payment rules, fees | JDK, `ledger.domain`, `shared.money`; no Spring, JDBC or HTTP |
| `com.ledgerline.payments.application` | `PaymentService`, `PaymentSteps` (one database transaction per step), `PaymentJobs`, the `ProcessorClient` port, metrics | payments domain and persistence, `ledger.application`, Spring |
| `com.ledgerline.payments.persistence` | `JdbcClient` repositories for payment tables, verifier queries | payments domain, Spring JDBC; used only by `payments.application` |
| `com.ledgerline.payments.adapter` | `HttpProcessorClient`: JDK HTTP client, Resilience4j circuit breakers, outcome classification | payments domain and application port; the only package using `java.net.http` or Resilience4j; nothing depends on it |
| `com.ledgerline.config` | Application configuration (clock, startup role check) | anything; nothing in `ledger` or `shared` depends on it |

Only `ledger.application` uses `ledger.persistence`, only persistence uses the PostgreSQL driver,
nothing depends on `api`, controllers exist only in `api`, the ledger depends on none of the outer
modules (including `payments`), payments reach the ledger only through `ledger.application` and
`ledger.domain`, verification reaches payments only through `payments.application`, no class
depends on the simulator, and there are no package cycles.

## Ledger schema

All tables live in schema `ledger`. The ledger tables below are created by migrations V2 to V4;
V5 narrows the runtime role's update privilege on balances; V6 to V8 add attribution, API keys,
idempotency keys and verification runs (see [API and security tables](#api-and-security-tables));
V9 adds transaction kinds, reversal and adjustment links; V10 accounting periods and closing
balances; V11 holds; V12 generalizes idempotency keys to every idempotent operation (see
[Holds, reversals and periods](#holds-reversals-and-periods)); V13 adds a named capture-limit check; V14
account system roles and FX conversion records (see [FX conversion](#fx-conversion)).

```mermaid
erDiagram
    currencies ||--o{ ledgers : "default currency"
    currencies ||--o{ accounts : "currency"
    ledgers ||--o{ accounts : "contains"
    ledgers ||--o{ ledger_transactions : "contains"
    accounts ||--|| account_balances : "materialized balance"
    accounts ||--o{ entries : "(id, ledger_id, currency)"
    ledger_transactions ||--|{ entries : "(id, ledger_id, effective_at)"
    ledger_transactions ||--o| fx_conversions : "FX_CONVERSION record"
    accounts ||--o{ fx_conversions : "source and target (id, ledger_id, currency)"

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
        text system_role "FX_POSITION, unique per ledger and currency"
        timestamptz created_at
    }
    ledger_transactions {
        uuid id PK
        uuid ledger_id FK
        text status "PENDING POSTED ARCHIVED"
        text kind "STANDARD HOLD_AUTHORIZATION HOLD_CAPTURE REVERSAL ADJUSTMENT FX_CONVERSION"
        uuid reverses_transaction_id FK "unique when set"
        uuid adjusts_transaction_id FK
        text reason "required for ADJUSTMENT"
        text description
        timestamptz effective_at
        timestamptz created_at
        bigint booking_seq "identity, unique"
        uuid created_by_api_key_id FK "not null"
        text external_reference "1 to 128 chars"
        jsonb metadata "object"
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
    fx_conversions {
        uuid id PK
        uuid ledger_id FK
        uuid transaction_id FK "unique"
        uuid source_account_id FK
        uuid target_account_id FK
        char3 source_currency "differs from target"
        char3 target_currency
        bigint source_amount_minor "greater than 0"
        bigint target_amount_minor "greater than 0"
        numeric rate "greater than 0, below 1e9, scale at most 12"
        numeric unrounded_target_minor "exact"
        text rounding_mode "HALF_EVEN"
        numeric residual_minor "unrounded minus target"
        text rate_source "1 to 64 chars"
        text quote_reference "1 to 128 chars"
        uuid created_by_api_key_id FK
        timestamptz created_at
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
- `PENDING` transactions and entries are written only for hold authorizations; they move to
  `ARCHIVED` and `DISCARDED` when the hold closes. Every other transaction is written `POSTED`.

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

### API and security tables

```mermaid
erDiagram
    api_keys ||--o{ ledger_transactions : "created_by_api_key_id"
    api_keys ||--o{ idempotency_keys : "namespace"
    ledgers ||--o{ api_keys : "optional restriction"
    ledgers ||--o{ idempotency_keys : "ledger"
    ledger_transactions ||--o| idempotency_keys : "transaction_id"
    ledgers ||--o{ verification_runs : "ledger"
    api_keys ||--o{ verification_runs : "requested by"

    api_keys {
        uuid id PK
        text name
        bytea secret_hash "SHA-256, 32 bytes"
        text_array scopes "ledger:read post admin"
        uuid ledger_id FK "nullable"
        timestamptz created_at
        timestamptz revoked_at
    }
    idempotency_keys {
        uuid api_key_id PK
        text idempotency_key PK "1 to 255 visible ASCII"
        uuid ledger_id FK
        bytea request_fingerprint "SHA-256"
        uuid transaction_id FK "unique, null until completed"
        smallint response_status "2xx"
        text response_body "IS JSON OBJECT, exact bytes"
        timestamptz created_at
        timestamptz completed_at
    }
    verification_runs {
        uuid id PK
        uuid ledger_id FK
        text trigger_kind "SCHEDULED ON_DEMAND"
        uuid requested_by_api_key_id FK
        timestamptz started_at
        timestamptz finished_at
        text status "PASSED FAILED"
        text snapshot_isolation
        bigint transactions_checked
        bigint entries_checked
        bigint accounts_checked
        int violation_count
        jsonb violations "array"
    }
```

- Transactions written before attribution existed reference the system principal
  `00000000-0000-0000-0000-000000000000` (revoked, unmatchable hash).
- `ledger_transactions_external_reference_idx (ledger_id, external_reference)`, partial on
  non-null references, serves reconciliation lookups.
- `idempotency_keys`: the completion columns are all null (claimed) or all set (completed), except
  that a hold release has no transaction; `transaction_id` is unique, so a transaction is the result
  of at most one key; `operation` names the idempotent operation and `response_location` the
  `Location` header to replay.
- `verification_runs`: `status` must agree with `violation_count`, and `finished_at >= started_at`.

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
| The flags that check reads equal the account's | Foreign key `account_balances_account_fk (account_id, normal_balance, allow_negative)`; `NO ACTION` blocks changing them on the account | `23503` |
| A claimed idempotency key is completed before commit | Deferred constraint trigger `idempotency_keys_completed_at_commit` | `LL030` |
| An idempotency key is completed once and never changed or deleted | Trigger `idempotency_keys_immutable`; truncation rejected | `LL031`, `LL012` |
| A reversal's target is POSTED, not a reversal, not effective later | Deferred constraint trigger `ledger_transactions_reversal_mirrors_target` | `LL040` |
| A reversal's entries mirror the target's posted entries exactly | Same check, also fired by `entries_linked_transaction_consistent` | `LL041` |
| A transaction is reversed at most once | Unique partial index `ledger_transactions_reverses_key` | `23505` |
| `REVERSAL` has a target; `ADJUSTMENT` has a reason; links stay in the ledger | Check constraints; composite foreign keys `(…_transaction_id, ledger_id)` | `23514`, `23503` |
| Kind and links never change | Trigger `ledger_transactions_immutable` (all columns but status) | `LL020` |
| A hold is created `AUTHORIZED` and moves once to a terminal state; identity columns fixed | Trigger `holds_lifecycle` | `LL060` |
| Holds are never deleted or truncated | Trigger `holds_lifecycle`; statement trigger | `LL061`, `LL012` |
| Hold state, closing columns and captured amount agree | Check `holds_state_consistent` | `23514` |
| A hold agrees with its authorization and capture transactions | Deferred constraint trigger `holds_consistent_with_transactions` | `LL062` |
| No hold transaction exists without its hold | Deferred constraint triggers `ledger_transactions_hold_linked`, `entries_linked_transaction_consistent` | `LL063` |
| Only a pending hold authorization can be archived | Function `archive_hold_authorization` | `LL064` |
| A new transaction is effective in an existing period | Trigger `ledger_transactions_require_open_period` | `LL070` |
| ... and that period is open | Same trigger, after the period gate and `FOR SHARE` | `LL071` |
| Periods of a ledger never overlap | Exclusion constraint `accounting_periods_no_overlap` (`btree_gist`) | `23P01` |
| Periods are created open and only move `OPEN -> CLOSED`; range fixed | Triggers `accounting_periods_guard_insert`, `accounting_periods_guard_update` | `LL072` |
| Periods close in order | Trigger `accounting_periods_guard_update` | `LL073` |
| No period is opened before a closed one | Trigger `accounting_periods_guard_insert` | `LL074` |
| Periods and closing balances are never deleted; closing balances never change | Triggers; statement triggers | `LL075`, `LL076`, `LL012` |
| Closing balances exist only for closed periods | Trigger `period_closing_balances_guard` | `LL076` |
| Captured amount never exceeds the authorized amount | Check `holds_captured_within_authorized` (evaluated before `holds_state_consistent`, which also implies it) | `23514` |
| An account's system role never changes; FX position accounts allow negative balances; one per ledger and currency | Trigger `accounts_system_role_immutable`; check `accounts_fx_position_allows_negative`; unique partial index `accounts_ledger_currency_system_role_key` | `LL087`, `23514`, `23505` |
| Exactly one conversion record per `FX_CONVERSION` transaction, none for other kinds | Deferred constraint triggers `fx_conversions_consistent_with_transaction`, `ledger_transactions_fx_conversion_recorded`; unique `fx_conversions_transaction_key` | `LL080`, `23505` |
| The transaction is POSTED with exactly the four posted legs: source debit, source-currency FX position credit, target-currency FX position debit, target credit | Same check, also fired by `entries_linked_transaction_consistent` | `LL081` |
| Both currencies have an FX position account in the ledger | Same check | `LL082` |
| `unrounded_target_minor = source_amount_minor * rate * 10^(target exponent - source exponent)`, exactly | Same check (`numeric`) | `LL083` |
| `target_amount_minor = unrounded_target_minor - residual_minor` and `abs(residual_minor) <= 0.5` | Same check | `LL084` |
| The target is the HALF_EVEN rounding of the unrounded amount (floor and fraction; a tie goes to the even neighbour) | Same check | `LL085` |
| Currencies differ; amounts positive; rate positive, below 1e9 with at most 12 fractional digits; rounding mode `HALF_EVEN` | Check constraints on `fx_conversions` | `23514` |
| Conversion records are never changed, deleted or truncated | Trigger `fx_conversions_append_only`; statement trigger | `LL086`, `LL012` |

The schema owner could still drop or disable these triggers; the owner role is used only by
migrations, and the runtime role cannot do either.

### Runtime privileges

Each migration revokes everything from the runtime role and grants exactly what it needs:

| Table | `ledgerline_app` |
|---|---|
| `currencies` | `SELECT` |
| `ledgers`, `accounts`, `ledger_transactions`, `entries` | `SELECT, INSERT` |
| `account_balances` | `SELECT, INSERT`; `UPDATE` on `posted_debits`, `posted_credits`, `pending_debits`, `pending_credits`, `version`, `updated_at` only |
| `api_keys`, `verification_runs` | `SELECT, INSERT` |
| `idempotency_keys` | `SELECT, INSERT`; `UPDATE` on `transaction_id`, `response_status`, `response_body`, `completed_at`, `resource_type`, `resource_id`, `response_location` only |
| `holds` | `SELECT, INSERT`; `UPDATE` on `state`, `captured_amount_minor`, `capture_transaction_id`, `closed_by_api_key_id`, `closed_at` only |
| `accounting_periods` | `SELECT, INSERT`; `UPDATE` on `status`, `closed_at`, `closed_by_api_key_id` only (also what `FOR SHARE` needs) |
| `period_closing_balances` | `SELECT, INSERT` |
| `fx_conversions` | `SELECT, INSERT` |
| `flyway_schema_history` | `SELECT` |

The runtime role still has no `UPDATE` on `entries` or `ledger_transactions`. Archiving a hold
authorization goes through `archive_hold_authorization(uuid)`, a `SECURITY DEFINER` function owned
by the schema owner with a fixed `search_path`, which can only move a pending `HOLD_AUTHORIZATION`
to `ARCHIVED` and its entries to `DISCARDED`. The runtime role may execute exactly that function,
`lock_period_administration(uuid)`, `lock_period_gate(uuid, boolean)` and the read-only checks its
own triggers call (`check_reversal`, `check_hold`, `check_hold_transaction`,
`check_fx_conversion`); `LedgerPrivilegesIT` asserts the list.

### Database rejections

Java checks every domain rule before writing; the database checks the same rules again. Every
database rejection goes through one translation (`LedgerSqlErrors.classify`, used by
`DatabaseRejections`):

- A violation of a constraint or trigger that corresponds to a domain rule becomes that rule's
  ledger error and HTTP status, for example `holds_captured_within_authorized` becomes
  `CAPTURE_EXCEEDS_AUTHORIZED` (422) and `account_balances_available_non_negative` becomes
  `INSUFFICIENT_AVAILABLE_BALANCE` (422).
- A violation with no single domain meaning (for example `entries_account_fk`, which cannot tell a
  missing account from a currency or ledger mismatch, or the `LL08x` FX checks, whose inputs are
  computed by the server) is returned unchanged and answered with 500.
- Either way, a rejection of a rule Java should have caught first increments
  `ledger_database_backstop_rejections_total{constraint,mapped}` (the constraint name, or the
  SQLSTATE for a trigger; `mapped` is `true` when the rejection became a ledger error and `false`
  when it was returned unchanged) and logs one WARN line with the constraint, SQLSTATE and ledger error only, no
  values. Rules the database is meant to detect first (`accounts_ledger_code_key`,
  `accounts_ledger_currency_system_role_key`, `accounting_periods_no_overlap`) are translated but
  not counted.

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
6. `SET CONSTRAINTS ledger.entries_transaction_balanced, ledger.ledger_transactions_has_entries
   IMMEDIATE`, so the deferred balance triggers run inside the method and a violation is
   translated into a ledger error rather than surfacing from the commit. The idempotency
   completion trigger is deliberately left deferred to commit, because the key is completed after
   the posting returns.

Known database rejections (`LL001` to `LL003`, the no-negative check, duplicate account codes)
are translated to ledger error codes; anything else propagates unchanged.

## Holds, reversals and periods

```mermaid
erDiagram
    ledgers ||--o{ holds : "contains"
    ledgers ||--o{ accounting_periods : "contains"
    ledger_transactions ||--o| holds : "authorization_transaction_id"
    ledger_transactions ||--o| holds : "capture_transaction_id"
    ledger_transactions ||--o| ledger_transactions : "reverses_transaction_id"
    accounting_periods ||--o{ period_closing_balances : "closing balances"
    accounts ||--o{ period_closing_balances : "per account"

    holds {
        uuid id PK
        uuid ledger_id FK
        uuid authorization_transaction_id FK "unique"
        uuid source_account_id FK
        uuid destination_account_id FK
        char3 currency
        bigint authorized_amount_minor
        text state "AUTHORIZED CAPTURED RELEASED EXPIRED"
        bigint captured_amount_minor
        uuid capture_transaction_id FK "unique"
        timestamptz expires_at
        uuid created_by_api_key_id FK
        uuid closed_by_api_key_id FK
        timestamptz created_at
        timestamptz closed_at
    }
    accounting_periods {
        uuid id PK
        uuid ledger_id FK
        timestamptz starts_at "inclusive"
        timestamptz ends_at "exclusive"
        text status "OPEN CLOSED"
        timestamptz closed_at
        uuid closed_by_api_key_id FK
    }
    period_closing_balances {
        uuid period_id PK
        uuid account_id PK
        char3 currency
        bigint posted_debits
        bigint posted_credits
    }
```

### Hold state machine

```mermaid
stateDiagram-v2
    [*] --> AUTHORIZED: authorize (PENDING HOLD_AUTHORIZATION)
    AUTHORIZED --> CAPTURED: capture once, amount <= authorized (archive + POSTED HOLD_CAPTURE)
    AUTHORIZED --> RELEASED: release (archive)
    AUTHORIZED --> EXPIRED: expiry job at or after expires_at (archive, system principal)
    CAPTURED --> [*]
    RELEASED --> [*]
    EXPIRED --> [*]
```

Archiving moves the authorization `PENDING -> ARCHIVED` and its entries `PENDING -> DISCARDED`,
and removes the discarded amounts from the pending sums of both accounts, incrementing each
account's balance version once per discarded entry. Capture is a separate transaction effective at
capture time ([ADR-0013](adr/0013-capture-as-separate-transaction.md)). The expiry job
(`ledgerline.holds.expiry.*`; by default every minute after a 30 s initial delay, up to 50
batches of 100 per run) selects due holds
with `FOR UPDATE SKIP LOCKED`, so it never waits for, or conflicts with, a capture or release in
progress, and concurrent runs on several instances skip each other's holds.

### Period enforcement

Every insert into `ledger_transactions` passes `ledger_transactions_require_open_period`, which
finds the covering period, takes its gate in shared mode, then reads the period row `FOR SHARE`
and requires `OPEN`. Closing (`PeriodService.close`) takes the ledger's period administration
lock, then the period's gate exclusively, then the row `FOR UPDATE`, sets `CLOSED` with
`closed_at = clock_timestamp()`, and writes the closing balances from the entries in the same
transaction ([ADR-0014](adr/0014-period-enforcement.md)). At Read Committed a posting that waited
for the close re-reads the updated row and sees `CLOSED`; the close waits for postings already
inside the period, so its closing balances include them and their `created_at` precedes
`closed_at`. The gate is a transaction-scoped advisory lock: PostgreSQL queues lock requests
fairly, so postings arriving after a waiting close queue behind it rather than starving it, which
the row lock alone did not ensure.

### Global lock order

Every operation that takes more than one of these locks takes them in this order, and never in
the reverse:

1. idempotency key (the claim on `idempotency_keys` or `payment_idempotency_keys`);
2. approval request row (`FOR UPDATE`, approvals only), then the reconciliation break row it names
   (`FOR UPDATE`, write-offs and manual matches);
3. payment row (`FOR UPDATE`; `FOR UPDATE SKIP LOCKED` in the resolver and crash recovery);
4. reversal target (advisory lock, reversals only);
5. settlement batch row (`FOR UPDATE`, batch close only; item inserts share-lock it);
6. merchant payout lock (advisory, payout assembly only), then the payout row (`FOR UPDATE`:
   outcomes, cancel, and the file job's lock of the date's `CREATED` payouts);
7. period administration (advisory, opening and closing periods only), then the accounting period
   (gate, then row: shared and `FOR SHARE` for postings, exclusive and `FOR UPDATE` for close);
8. hold row (`FOR UPDATE`, or `FOR UPDATE SKIP LOCKED` in the expiry job);
9. `account_balances` rows, in ascending `account_id`, in one statement.

An approval locks its request row, then (for a write-off or manual match) the break, and only
then lets the posting engine take the period gate and balance rows; the expiry job locks due
request rows with `SKIP LOCKED` and nothing else.
The period close locks the period and then reads entries; it never locks balance rows. Release
and expiry take no period lock because discarding writes no transaction. The expiry job locks
all due holds of a batch first, then all their balance rows in one ascending lock.
An FX conversion takes the idempotency key, the period, then its four balance rows (both
accounts and both FX position accounts) in one ascending lock, like any posting. A payment step
takes its key, then the payment row, and only then the ledger locks of the posting or hold
operation it performs; no payment lock is held during a processor call. A processor callback
inserts its inbox row first, then locks the payment row, then takes the ledger locks of what it
applies. A balance rebuild repair
locks only balance rows, in ascending order. A settlement close locks its batch row, then lets the
posting engine take the period gate and the receivable, clearing and fee expense balance rows; a
settlement job's session advisory lock is held on a separate connection outside any transaction
and is never waited for. Payout jobs work the same way: a session advisory lock per ledger,
currency and date, never waited for; assembly then takes the merchant's advisory lock and lets the
posting engine take the period gate and the payable and in-transit balance rows; an outcome or a
cancel locks the payout row, then posts. The file job locks only payout rows.

Writing an outbox event adds no lock: its aggregate version is allocated while the operation
already holds the aggregate's lock (the payment row for payment and refund events, the new row for
transaction and FX events, the period row for a close). Event consumers take only their own
per-aggregate advisory lock and never touch ledger or payment rows, and the relay holds no
database transaction while it waits for Kafka.

Webhook locks never mix with these: the fan-out share-locks the subscribed endpoint rows inside
the consumer's transaction, and the dispatcher's recording transaction locks the endpoint row, then
the delivery row. Disabling an endpoint locks it exclusively before canceling its pending
deliveries; redelivery and test pings share-lock the endpoint first. No HTTP request is made while
a database transaction is open.

## FX conversion

A conversion moves money between two accounts of different currencies through the ledger's FX
position accounts, resolved by `system_role = 'FX_POSITION'` and currency, so clients never need
the chart's codes ([ADR-0016](adr/0016-fx-conversion.md)). `FxConversionService.convert` runs in
one `READ COMMITTED` transaction:

1. Load both accounts and check they are in the ledger, in different currencies, and that the
   amount is in the source currency; resolve the two FX position accounts.
2. Compute the target with `FxMath`: `sourceMinor x rate x 10^(target exponent - source exponent)`
   exactly in `BigDecimal`, rounded HALF_EVEN to a whole minor unit; the residual is unrounded
   minus rounded.
3. Post one `FX_CONVERSION` transaction through `PostingService`, which takes the period gate and
   row, then the four balance rows in ascending account id, and applies the no-negative check.
4. Insert the `fx_conversions` record and fire the deferred FX checks immediately, so a failure is
   raised inside the service rather than at commit.

The residual is recorded on the conversion, not posted: both currencies' legs balance on their
own, so there is nothing to post it against. A conversion is reversed through the ordinary
reversal endpoint, which mirrors all four legs; the record stays as the history of the original.

## Payments

The `com.ledgerline.payments` module orchestrates payments over card processors and wallet holds.
It posts money only through the ledger's application layer (`PaymentLedger`) and never reads
ledger tables directly; the ledger does not depend on it. The processor simulator is a separate
application ([ADR-0020](adr/0020-processor-simulator-and-resilience.md)).

```mermaid
flowchart LR
    client[API client] --> api[api: PaymentController]
    api --> app[payments.application]
    app --> persistence[payments.persistence]
    app -->|port ProcessorClient| adapter[payments.adapter: HttpProcessorClient]
    adapter -->|HTTP, timeouts, circuit breaker| sim[(processor simulator)]
    app -->|PaymentLedger| ledger[ledger.application]
    persistence --> db[(PostgreSQL)]
    ledger --> db
```

### Payment tables

| Table | Purpose |
|---|---|
| `merchants` | Merchant with its payable account (credit-normal liability that may go negative), fee schedule (`fee_bps` 0 to 10000, `fee_fixed_minor`) and currency. Immutable. |
| `processor_integrations` | External processor endpoint shared by all ledgers: code unique across the database, base URL, the name of the configuration key holding its callback signing secret (`callback_secret_ref`, never the secret), enabled flag. Immutable. A disabled integration takes no new payments but still answers inquiries and has its callbacks accepted. |
| `processors` | A ledger's use of an integration, per currency: the integration (its code is the processor's code, bound by a composite foreign key), receivable account (debit-normal asset), priority, enabled flag. Routing uses enabled processors of enabled integrations. Immutable. |
| `payment_intents` | The payment and its state machine: method, amount, capture mode, simulated card token or wallet account, assigned processor, hold, captured amount, fee, capture and fee transactions, `next_resolution_at`, version. |
| `payment_attempts` | One row per processor request: operation, `SEND` or `INQUIRY`, processor idempotency key, attempt number, outcome, HTTP status, error class, latency. Append-only except completing a pending attempt once. |
| `payment_events` | Append-only timeline (sequence per payment, from and to status, cause, attempt, principal). Designed to be published through the outbox later. |
| `payment_idempotency_keys` | Client idempotency keys bound to a payment operation ([ADR-0019](adr/0019-payment-idempotency.md)). |
| `payment_refunds` | Refunds of a payment: amount, reason, status, refund transaction once succeeded. |
| `processor_callbacks` | Durable inbox of signed processor callbacks: raw body, event id, processing status, the request, payment and processor it matched, retry time ([ADR-0022](adr/0022-processor-callback-inbox.md)). |
| `balance_rebuilds` | Append-only audit of balance rebuild runs. |

Database enforcement: check constraints tie each method and status to the columns it requires
(a card payment has a processor once authorizing, a wallet payment a hold once authorized,
capture fields exactly when captured, captured amount at most the authorized amount, fee at most
the captured amount, card tokens of the form `tok_...` without long digit runs). The row trigger
`payment_intents_lifecycle` allows only the transitions below, requires the version to increase by
one, keeps identity columns immutable and processor, references and recorded outcomes write-once,
and rejects deletes (`LL101`). Attempts reference `(payment_id, processor_id)`, so they can only go
to the payment's processor, and at most one attempt per payment is pending (`LL104` for illegal
changes). Events and idempotency keys are immutable (`LL105`, `LL106`); merchants and processors
are immutable (`LL091`) and their accounts must have the right kind (`LL090`). Deferred triggers
check at commit that a captured card payment has exactly the matching `PAYMENT_CAPTURE`
transaction, that a wallet payment agrees with its hold and fee transaction (`LL100`), and that
every `PAYMENT_CAPTURE`, `PAYMENT_FEE` and `REFUND` transaction is recorded by a payment or refund
(`LL102`). Refunds (`payment_refunds`) are created `PROCESSING` and move only to `SUCCEEDED`,
`FAILED` or `UNKNOWN`, and from `UNKNOWN` to a final status (`LL109`). A deferred check, which
locks the payment row first so that concurrent refunds are checked one after the other, requires
the refunds that have not failed to stay within the captured amount (`LL111`), the payment status
to match the refunded total, and every `SUCCEEDED` refund to have its posted `REFUND` transaction
moving exactly its amount (`LL110`). Processor callbacks belong to exactly one processor
integration (`integration_id`, bound to the delivered code), have one effective row per
integration code and event id (a partial unique index; repeated deliveries are kept as `DUPLICATE`), are
received `PENDING` or `DUPLICATE`, keep their delivery immutable and their match write-once,
settle once (an `UNMATCHED` callback may still be matched later), stay frozen once settled, and
are never deleted or truncated (`LL112`).

### Payment state machine

Card payments go through in-flight and unknown states; wallet payments use the subset
`CREATED -> AUTHORIZED | DECLINED`, `AUTHORIZED -> CAPTURED | CANCELED | EXPIRED` and the refund
statuses, each step inside one database transaction. An authorization neither captured nor
canceled before `authorization_expires_at` moves to `EXPIRED` (see [Authorization
expiry](#authorization-expiry)). After capture the status follows the total refunded:
`PARTIALLY_REFUNDED` while part of the captured amount is, `REFUNDED` once all of it is; refunds
in progress or of unknown outcome do not change it. The Java table (`PaymentStatus`) and the database function
`payment_transition_allowed` are compared by a unit test.

```mermaid
stateDiagram-v2
    [*] --> CREATED
    CREATED --> AUTHORIZING
    CREATED --> FAILED: no processor available
    AUTHORIZING --> AUTHORIZED
    AUTHORIZING --> DECLINED
    AUTHORIZING --> FAILED
    AUTHORIZING --> AUTH_UNKNOWN
    AUTH_UNKNOWN --> AUTHORIZED
    AUTH_UNKNOWN --> DECLINED
    AUTH_UNKNOWN --> FAILED: rejected, or no record after the settle window
    AUTHORIZED --> CAPTURING
    AUTHORIZED --> CANCELING
    AUTHORIZED --> EXPIRED: expiry job at or after authorization_expires_at
    CAPTURING --> CAPTURED
    CAPTURING --> CAPTURE_UNKNOWN
    CAPTURING --> AUTHORIZED: not applied
    CAPTURE_UNKNOWN --> CAPTURED
    CAPTURE_UNKNOWN --> AUTHORIZED: not applied
    CANCELING --> CANCELED
    CANCELING --> CANCEL_UNKNOWN
    CANCELING --> AUTHORIZED: not applied
    CANCEL_UNKNOWN --> CANCELED
    CANCEL_UNKNOWN --> AUTHORIZED: not applied
    CAPTURED --> PARTIALLY_REFUNDED: refund confirmed
    CAPTURED --> REFUNDED: refund confirmed
    PARTIALLY_REFUNDED --> REFUNDED: refund confirmed
    DECLINED --> [*]
    FAILED --> [*]
    CANCELED --> [*]
    REFUNDED --> [*]
    EXPIRED --> [*]
```

An AUTOMATIC payment starts its capture, as a separate attempt, right after a successful
authorization; a sweep captures AUTOMATIC card payments left authorized by an interrupted request.
In-flight states act as a mutex (409 `PAYMENT_OPERATION_IN_PROGRESS`); unknown states return 409
`PAYMENT_OUTCOME_UNKNOWN` to new operations.

### Two-transaction protocol

No database transaction is open during a processor call
([ADR-0018](adr/0018-payment-execution-protocol.md)):

```mermaid
sequenceDiagram
    participant C as Client
    participant S as PaymentService
    participant DB as PostgreSQL
    participant P as Processor
    C->>S: POST /v1/payments/{id}/capture (Idempotency-Key)
    S->>DB: Txn A: claim key, lock payment, CAPTURING, PENDING attempt (key pay_<id>_capture_1), event
    DB-->>S: commit
    S->>P: POST /captures (Idempotency-Key, connect and read timeouts, circuit breaker)
    alt answer received
        P-->>S: CAPTURED / rejected
        S->>DB: Txn B: lock payment, complete attempt, CAPTURED + PAYMENT_CAPTURE posting (or AUTHORIZED)
        S-->>C: 201 with current payment
    else timeout, reset, 5xx, malformed
        S->>DB: Txn B: attempt UNKNOWN, CAPTURE_UNKNOWN
        S-->>C: 202 with current payment
        Note over S,P: resolver or client replay: GET /operations/{key} at the same processor
        S->>P: inquiry
        P-->>S: recorded result
        S->>DB: Txn B logic: CAPTURED + posting, or AUTHORIZED
    end
```

Outcome classes: `SUCCEEDED` and `DECLINED` (definite), `FAILED_NOT_SENT` (connection refused,
connect timeout, open circuit), `FAILED_DEFINITE` (4xx other than 408), `UNKNOWN` (read timeout,
connection lost after sending, 408, 5xx, malformed answer), and for inquiries `NOT_FOUND`.
Resolution (`PaymentJobs.resolveDue`, leased with `FOR UPDATE SKIP LOCKED`), crash recovery
(`PaymentJobs.recoverInterrupted`, pending attempts older than connect + read timeout + margin) and
the automatic-capture sweep run on a schedule (`ledgerline.payments.jobs.*`) and are disabled in
tests, which run them explicitly.

Each processor has two circuit breakers: one for operations and one for status inquiries, so an
open operation circuit does not stop unknown outcomes from resolving. The resolver backs off
exponentially per payment, with jitter, and defers (recording no attempt) while the inquiry
circuit is open. Routing picks the highest-priority enabled processor of the ledger and currency
whose operation circuit is not open; with none, the payment is recorded `FAILED` (`NO_PROCESSOR_AVAILABLE`) and the request
answered 503. Fees are `round_half_even(amount x fee_bps / 10000) + fee_fixed`, capped at the
captured amount, computed in the domain (`Fees`) and stored on the payment.

### Authorization expiry

A card authorization stays capturable at the processor for a limited time; a wallet payment is
authorized by a hold that the payment owns. `authorization_expires_at` is set once, when the
payment becomes `AUTHORIZED`: for a card payment, the first authorization request's `sent_at` plus
`ledgerline.payments.card-authorization-validity` (7 days by default), which is no later than the
processor's own window; for a wallet payment, the hold's `expires_at`
(`ledgerline.payments.wallet-hold-expiry`).

- A capture at or after the expiry is refused under the payment row lock with 409
  `PAYMENT_AUTHORIZATION_EXPIRED`, before any processor call. A processor that refuses a late
  capture (the simulator answers 409 `authorization_expired`) is a definite rejection: the payment
  returns to `AUTHORIZED` with no ledger effect and expires later. A cancel is still accepted until
  the job has run.
- `PaymentJobs.expireAuthorizations` takes one payment at a time with `FOR UPDATE SKIP LOCKED`,
  each in its own transaction, up to the batch size. A card payment moves to `EXPIRED` with no
  ledger effect. A wallet payment's hold is expired in the same transaction through
  `PaymentLedger.expireWalletHold` (hold row, then balance rows ascending): its pending entries are
  discarded, which needs no open period. Both are attributed to the system principal, with event
  cause `AUTHORIZATION_EXPIRED`.
- A wallet payment's hold carries `managed_by = 'PAYMENTS'`. The generic hold-expiry job selects
  only holds with `managed_by IS NULL`, and the generic hold API refuses a managed hold with 409
  `HOLD_MANAGED_BY_PAYMENT`.
- The database requires payment and hold to agree at commit: `AUTHORIZED` with `AUTHORIZED`,
  `EXPIRED` with `EXPIRED`, captured with `CAPTURED` for the captured amount, `CANCELED` with
  `RELEASED`. `check_payment` runs for every change of a payment, and the deferred trigger
  `holds_managed_consistent_with_payment` runs it for every change of a managed hold, so neither
  can change without the other.

### Processor callbacks

Processors also report outcomes by signed callback
([ADR-0022](adr/0022-processor-callback-inbox.md)). A verified delivery is stored in
`processor_callbacks` and applied in the same transaction, which commits before the processor is
answered:

```mermaid
sequenceDiagram
    participant P as Processor
    participant A as Callback endpoint
    participant DB as PostgreSQL
    P->>A: POST /v1/processor-callbacks/{integration code} (Processor-Timestamp, Processor-Signature)
    A->>A: integration's secret reference, HMAC check (constant time), timestamp within 5 minutes, strict JSON
    alt refused
        A-->>P: 401 or 400, nothing stored
    else verified
        A->>DB: insert inbox row PENDING (ON CONFLICT on processor and event id)
        alt event already received
            A->>DB: insert row DUPLICATE
        else first delivery
            A->>DB: savepoint: find request by key and operation among the integration's processors, lock payment row
            alt operation awaited under this key
                A->>DB: complete pending attempts, same transition as an inquiry (posting if confirmed), APPLIED
            else outcome already recorded
                A->>DB: NO_OP if it agrees, CONFLICT if not (no change)
            else no such request yet
                A->>DB: UNMATCHED, retried within the window
            end
            Note over A,DB: on failure: roll back to savepoint, row stays PENDING with a retry time
        end
        DB-->>A: commit
        A-->>P: 200 {callbackId, status}
    end
```

`PaymentJobs.retryCallbacks` processes again rows still `PENDING` after a failure and `UNMATCHED`
rows within their window (`FOR UPDATE SKIP LOCKED`). A callback that confirms an authorization of
an AUTOMATIC payment starts its capture after commit.

### Balance rebuild

`POST /v1/ledgers/{ledgerId}/balance-rebuilds` (admin) recomputes every balance row of a ledger
from its entries: posted and pending-only sums, and a version of one step per entry and per
discarded entry. `VERIFY` (the default) reads in one REPEATABLE READ snapshot and changes nothing.
`REPAIR` is rejected with 409 `NO_BALANCE_DRIFT` unless a row differs; it locks the differing
balance rows in ascending account order (the posting lock order), recomputes them from the entries
visible once locked, rewrites each row only if it still holds the values the difference was
computed from, logs a warning and counts the rewritten rows in `ledger_balance_repairs_total`.
Every run is recorded in `balance_rebuilds` with the requesting key and each account's values
before and after.

## Event backbone

Kafka distributes facts that PostgreSQL has already committed. It is never part of a balance
calculation: the ledger stays authoritative, and an event outage delays only consumers.

Delivery semantics: **effectively-once business effects**, meaning at-least-once delivery plus
idempotent consumers whose side effects and deduplication record commit in one database
transaction. End-to-end exactly-once delivery is not claimed.

### Events and topics

| Event | Topic | Key | Written when |
|---|---|---|---|
| `LedgerTransactionPosted` | `ledgerline.ledger.transactions` | transaction id | a transaction is inserted as `POSTED` (postings, captures, reversals, adjustments, FX legs, payment captures, fees, refunds) |
| `PaymentStatusChanged` | `ledgerline.payments` | payment id | a payment timeline row records a status change |
| `RefundStatusChanged` | `ledgerline.payments` | payment id | a payment timeline row records a refund transition |
| `FxConversionExecuted` | `ledgerline.fx` | conversion id | an FX conversion is recorded |
| `AccountingPeriodClosed` | `ledgerline.periods` | period id | a period is closed, with its closing balances |
| `SettlementBatchClosed` | `ledgerline.settlement` | batch id | a settlement batch is closed, with its totals and settlement transaction |

Schemas are Avro records in namespace `com.ledgerline.events.v1`
(`ledger-service/src/main/avro`), registered under `RecordNameStrategy` subjects with FULL_TRANSITIVE
compatibility ([ADR-0026](adr/0026-schema-registry.md)). Each event carries an envelope: event id,
event type and schema version, occurred and recorded time, aggregate type, id and version
(contiguous per aggregate from 1), ledger id, correlation id (from `X-Correlation-Id` on HTTP
requests, otherwise random) and producer. Money is `long` minor units with a currency code;
rates, unrounded results and residuals are decimal strings. Events carry the facts a consumer
needs, so consumers never call back into the ledger. Refund events share the payment's key so
that one payment's events stay in one partition, in order.

### Outbox

`outbox_events` stores each event as Avro JSON (`payload_json`, `jsonb`) with its envelope fields
as columns ([ADR-0024](adr/0024-outbox-storage-and-completeness.md)). `OutboxWriter` writes it in
the fact's transaction, allocating the aggregate version under the aggregate's existing lock.
Deferred constraint triggers require exactly one event per new fact (`LL123`) and a fact for every
event (`LL124`); rows are append-only apart from their publication state (`LL120` to `LL122`).

### Relay

One relay per database publishes, elected by a session advisory lock on a dedicated connection
([ADR-0025](adr/0025-relay-leadership-and-ordering.md)). It reads `published_at IS NULL` rows in
`seq` order, serializes them with the registry, sends them with an idempotent producer
(`acks=all`), and marks them published after the acknowledgements, in a short transaction. It
never uses a "last published seq" watermark: identity values can commit out of order, and a
watermark would skip a row that commits late. On a failure it stops at the failed row and retries
the batch after a capped, jittered backoff.

### Consumers

`IdempotentConsumer` runs each event in one transaction: per-aggregate advisory lock, inbox check,
version check (older is `STALE`, a gap is `PARKED`), inbox insert, effect, position update. The
listener acknowledges the offset only after the commit. Failures retry with backoff; records that
cannot be read or keep failing go to `<topic>.dlt`, from where an admin endpoint replays them
once each ([ADR-0027](adr/0027-consumer-inbox-and-projections.md)).

The merchant activity projection (`merchant_activity`, `GET /v1/merchants/{id}/activity`) is the
first consumer. A rebuild consumes from the earliest offset into a new version under a new
consumer group and switches reads in one update once it has caught up. A separate projection
health report compares it with the payment tables; the invariant verifier does not, because the
projection is eventually consistent.

### Sequence

```mermaid
sequenceDiagram
    participant S as Application service
    participant DB as PostgreSQL
    participant R as Outbox relay (leader)
    participant SR as Schema Registry
    participant K as Kafka
    participant C as Consumer
    S->>DB: BEGIN; fact rows; outbox row (same transaction)
    DB-->>S: COMMIT (deferred checks: one event per fact)
    loop while leader
        R->>DB: SELECT ... WHERE published_at IS NULL ORDER BY seq
        R->>SR: serialize with registered schema
        R->>K: send (idempotent, acks=all, key = aggregate id)
        K-->>R: acknowledgements
        R->>DB: UPDATE published_at (short transaction)
    end
    K->>C: deliver (at least once)
    C->>DB: BEGIN; inbox insert; effect; position; COMMIT
    C->>K: commit offset (after the database commit)
```

### Failure handling

| Failure | Behaviour |
|---|---|
| Broker down | API unaffected; outbox rows accumulate; relay retries with backoff and drains in order. |
| Registry down | Relay cannot serialize, publishes nothing and retries; no data loss. |
| Relay crash after acknowledgement, before marking | Rows published again; consumers record `DUPLICATE` and skip them. |
| Two relay instances | Only the advisory-lock holder publishes; the other takes over when the holder's session ends. |
| Consumer crash after commit, before offset commit | Event redelivered; inbox skips it. |
| Rebalance | New partition owner may see events again; inbox and per-aggregate lock make that harmless. |
| Poison or failing record | Dead-letter topic after bounded retries; successors of the same aggregate are parked; replay after the fix. |
| Late-committing row with a lower `seq` | Published on the next batch, because selection is by `published_at IS NULL`. |

## Merchant webhooks

Signed HTTP webhooks to merchants are the first consumer of the event backbone outside Ledgerline
([ADR-0028](adr/0028-webhook-delivery.md)). The public contract, separate from the internal Avro
events, is [docs/api/WEBHOOKS.md](api/WEBHOOKS.md) with JSON Schemas in
[docs/api/webhooks/](api/webhooks/). Delivery is at least once; receivers deduplicate by the event
id and order by `aggregate_version`.

Module `com.ledgerline.webhooks`: `domain` (event types, signatures, retry schedule, delivery
outcome, URL and address policy; no Spring, JDBC or HTTP client), `application` (fan-out consumer,
dispatcher, administration, payload rendering, secret encryption, metrics), `persistence`
(`JdbcClient` repositories, used only by the application layer) and `http` (the Apache HttpClient 5
sender behind the `WebhookSender` port). Webhooks read payment events and merchants; the ledger,
payments, outbox and consumer modules do not depend on webhooks. ArchUnit enforces these rules.

### Webhook tables

| Table | Purpose |
|---|---|
| `webhook_endpoints` | Merchant endpoint: URL, subscribed event types (1 to 16, never `webhook.ping`), `ENABLED` or `DISABLED` with a reason (`MANUAL`, `GONE`, `FAILING`). Composite FK to the merchant and its ledger. |
| `webhook_secrets` | Signing secrets, AES-256-GCM ciphertext with nonce and key id ([ADR-0029](adr/0029-webhook-secret-encryption.md)); `ACTIVE`, `RETIRING` (until `retires_at`) or `RETIRED`; at most one `ACTIVE` per endpoint. |
| `webhook_deliveries` | One row per endpoint and public event (`UNIQUE (endpoint_id, event_id)`), with the exact body sent on every attempt, status, attempt counters, lease and next attempt time. |
| `webhook_delivery_attempts` | One row per attempt: lease id, the secrets it was signed with, HTTP status or error class, latency and up to 256 bytes of the response; finished once, otherwise append-only. |
| `webhook_idempotency_keys` | Idempotency records of endpoint creation, secret rotation and redelivery; the stored response never contains a secret. |

Row triggers (`LL127` to `LL132`) allow only the transitions below, keep identities and bodies
immutable, require a claim to start a new attempt under a new lease and a redelivery to start a new
attempt cycle, refuse an attempt beyond the cycle's stored cap (`max_attempts`), and make completed
deliveries final. No webhook row can be deleted or truncated. The
runtime role may update only the mutable columns.

### Fan-out and dispatch

```mermaid
sequenceDiagram
    participant K as Kafka (ledgerline.payments)
    participant F as Fan-out consumer
    participant DB as PostgreSQL
    participant D as Dispatcher
    participant R as Merchant receiver
    K->>F: PaymentStatusChanged / RefundStatusChanged
    F->>DB: BEGIN; inbox row; share-lock subscribed endpoints
    F->>DB: INSERT delivery per endpoint ON CONFLICT (endpoint_id, event_id) DO NOTHING
    F->>DB: COMMIT
    F->>K: commit offset
    D->>DB: Txn A: fail lease-expired rows at their attempt cap (no request)
    D->>DB: claim due rows with an attempt left FOR UPDATE SKIP LOCKED, set DELIVERING, insert attempt
    D->>DB: COMMIT
    D->>D: resolve host, check every address, sign with ACTIVE and RETIRING secrets
    D->>R: POST stored body to the checked address (no transaction open)
    R-->>D: status, or timeout or connection failure
    D->>DB: Txn B: lock endpoint, lock delivery, finish attempt
    alt still DELIVERING under this lease
        D->>DB: SUCCEEDED, PENDING with next retry, FAILED, or CANCELED; disable endpoint on 410 or repeated failure
    else lease expired and taken over
        D->>DB: record the attempt only
    end
    D->>DB: COMMIT
```

### Delivery state machine

```mermaid
stateDiagram-v2
    [*] --> PENDING: fan-out or test ping
    PENDING --> DELIVERING: claimed (attempt n, new lease)
    DELIVERING --> DELIVERING: lease expired, attempt left, claimed again (attempt n+1)
    DELIVERING --> FAILED: lease expired at the attempt cap (ATTEMPTS_EXHAUSTED_UNRECORDED)
    DELIVERING --> SUCCEEDED: 2xx
    DELIVERING --> PENDING: failure, retries left
    DELIVERING --> FAILED: 410, or retries used up
    DELIVERING --> CANCELED: endpoint disabled meanwhile
    PENDING --> CANCELED: endpoint disabled
    FAILED --> PENDING: redelivery (new attempt cycle)
    CANCELED --> PENDING: redelivery (new attempt cycle)
    SUCCEEDED --> [*]
```

### Outbound requests

The sender resolves the host through a validating resolver: every address must be public (not
loopback, private, link-local, carrier-grade NAT, multicast, unspecified or reserved), and the
connection goes to exactly those addresses while `Host` and TLS SNI keep the host name
([ADR-0030](adr/0030-webhook-ssrf-protection.md)). Redirects are refused, there are no client
retries or proxies, the connect and total limits are 10 s each, and at most 256 bytes of the
response are read. The same address checks run when an endpoint is registered or its URL changes.

## Settlement

The `settlement` module (`com.ledgerline.settlement`: `domain`, `application`, `persistence`)
groups each processor's captured and refunded card items into one batch per settlement date and
posts the batch when it closes ([ADR-0031](adr/0031-spring-batch-settlement-jobs.md),
[ADR-0032](adr/0032-settlement-accounting.md), [ADR-0033](adr/0033-settlement-calendar-rules.md)).
It posts only through `ledger.application.SettlementPostings`; ArchUnit keeps its domain free of
Spring, JDBC and Spring Batch.

### Settlement tables

| Table | Contents | Rules |
|---|---|---|
| `business_calendars` | code, IANA time zone | zone checked against `pg_timezone_names`; immutable, never deleted (`LL140`) |
| `calendar_holidays` | calendar, date, name | unique per calendar and date; deletable, never updated |
| `settlement_terms` | integration, currency, calendar, cutoff local time, lag (0 to 30 business days) | one row per integration and currency; only the terms and audit columns change |
| `processor_fee_schedules` | integration, currency, basis points (0 to 10,000), fixed minor units, refund policy (`NONE`, `CHARGE`) | one row per integration and currency; only the fee and audit columns change |
| `settlement_batches` | integration, ledger, processor, currency, settlement date, status, totals, settlement transaction, closer, close time | unique per integration, ledger, currency and date; created `OPEN`, then `CLOSING`, then `CLOSED`; totals present exactly when closed, net = gross - fee; a transaction exactly when money moved; closed batches final and never deleted (`LL141`); a commit never leaves one `CLOSING` and closed totals equal the items (`LL143`) |
| `settlement_items` | batch, payment or refund, source transaction, kind, gross (captures positive, refunds negative), processor fee, net, recorded time, late flag | unique source transaction; fee between 0 and the absolute gross; admitted only into an `OPEN` batch and only for a POSTED card capture or succeeded refund of the batch's processor, ledger and currency with the exact signed amount and time (`LL142`, which share-locks the batch row); immutable and never deleted |

Spring Batch's job repository lives in schema `batch` (`BATCH_` tables created by migration, not
by Spring Batch). Runtime privileges are listed in [ADR-0031](adr/0031-spring-batch-settlement-jobs.md).

### Job flow

```mermaid
flowchart TD
    trigger["Scheduler after cutoff + grace, or POST /v1/settlement-jobs"] --> lock{"Session advisory lock on the batch"}
    lock -- taken --> running["SETTLEMENT_JOB_RUNNING"]
    lock -- acquired --> instance{"Job instance for integration, ledger, currency, date"}
    instance -- completed --> noop["Return the completed execution (alreadyComplete)"]
    instance -- new or failed --> assign
    subgraph assign["assignItemsStep: one transaction per chunk"]
        read["Read settleable captures and refunds recorded before settledBefore, not yet in a batch (keyset)"] --> price["Recompute settlement date, compute fee, mark late"]
        price --> write["Create batch OPEN if absent; insert items ON CONFLICT DO NOTHING; skip if batch not OPEN"]
    end
    assign --> close
    subgraph close["closeBatchStep: one transaction"]
        lockrow["Lock batch row FOR UPDATE; stop if absent or CLOSED"] --> closing["OPEN -> CLOSING; total the items"]
        closing --> post["Post SETTLEMENT through the posting engine (period gate, balance rows)"]
        post --> closed["CLOSING -> CLOSED; write SettlementBatchClosed to the outbox"]
    end
```

### Batch state machine

```mermaid
stateDiagram-v2
    [*] --> OPEN: first chunk with items
    OPEN --> CLOSING: close step, under the row lock
    CLOSING --> CLOSED: same transaction (a commit in CLOSING is rejected)
    CLOSED --> [*]
```

Items enter only `OPEN` batches. An item found after its batch closed waits and is assigned,
marked late, to the batch of a later settlement date.

### Accounting flow

```mermaid
flowchart LR
    capture["Capture: DR processor receivable, CR merchant payable"] --> recv[("Processor receivable")]
    refund["Refund: DR merchant payable, CR processor receivable"] --> recv
    recv -- "Settlement: CR receivable G" --> stl["SETTLEMENT transaction"]
    stl -- "DR settlement clearing N" --> clearing[("Settlement clearing")]
    stl -- "DR processor fee expense F" --> fee[("Processor fee expense")]
    clearing -. "reconciliation (not built): DR bank cash, CR clearing" .-> bank[("Bank cash")]
```

With G the batch gross, F its fee and N = G - F; a negative gross or net flips that line's side.
Platform fees (`FEE_REVENUE`, charged to merchants at capture) are separate from processor fees.

### Simulator settlement reports

The processor simulator keeps its own record of every capture and refund it applied, its own copy
of each integration's settlement terms and fee schedule (`PUT /admin/settlement-terms`), and
produces a report for a currency and settlement date (`POST /admin/settlement-reports`, or the
`:processor-simulator:generateSettlementReport` Gradle task). The report is CSV with Unix line
endings:

- header `H,1,<settlement date>,<currency>,<batch reference>` (1 is the format version);
- a column line `record_type,settlement_date,batch_reference,processor_reference,merchant_reference,authorization_reference,operation,gross_minor,fee_minor,net_minor,currency,captured_at`;
- one `D` row per settled operation (`merchant_reference` is the processor key Ledgerline sent);
- trailer `T,<row count>,<gross>,<fee>,<net>` over the rows as reported.

Discrepancies are planted per operation from a seed and per-type rates (at most one per operation,
rates summing to at most 1): `MISSING`, `DUPLICATED`, `AMOUNT_MISMATCH`, `FEE_MISMATCH`,
`TIMING_SHIFT` (reported one business day late), `UNKNOWN_EXTRA` and `CURRENCY_MISMATCH`. Each is
written to a JSON Lines ground-truth file (`"synthetic": true`, with the expected row, the
reported row or rows, and for timing shifts the direction `SHIFTED_OUT` or `SHIFTED_IN`). The same
seed and inputs give byte-identical files. Ingesting these reports is reconciliation's job.

## Payouts

The `payouts` module (`com.ledgerline.payouts`: `domain`, `application`, `persistence`) pays
merchants what the platform owes them on a schedule and writes the bank instruction files
([ADR-0034](adr/0034-payout-eligibility-and-accounting.md), [ADR-0035](adr/0035-payout-files.md),
[PAYOUTS.md](api/PAYOUTS.md)). It posts only through `ledger.application.PayoutPostings` and reads
payments, settlement and ledger data only through the read-only views those modules own
([table ownership](#table-ownership-and-read-only-views), [ADR-0036](adr/0036-read-only-views-across-modules.md)).

### Payout tables and views

| Object | Contents | Rules |
|---|---|---|
| `merchant_payout_settings` | merchant (and its ledger and currency), schedule (`DAILY`, or `WEEKLY` with a day), calendar, lag to arrival (0 to 10 business days), minimum payout, destination token and last four digits, payouts enabled, wallet hold (0 to 30 business days) | one row per merchant; token `^dtok_[a-z0-9]{24}$`, last four exactly four digits, so no account number fits; identity immutable, never deleted (`LL150`) |
| `payouts` | merchant, ledger, currency, payout date, expected arrival, status, amount, item count, destination token copied from the settings, payout and reversal transactions, file, return reason, creating and outcome API keys, transition times | `CREATED -> SUBMITTED -> PAID or RETURNED`, `CREATED -> CANCELED`; terminal states final; identity, amount and destination immutable; a file from submission on; never deleted (`LL150`); totals, postings and item release checked at commit (`LL152`); the payable must stay funded (`LL155`) |
| `payout_items` | payout, source transaction, movement (capture, fee, refund), signed merchant amount, active flag, deactivation time | at most one active item per source transaction (partial unique index); admitted only for an eligible movement with its exact amount (`LL151`); only `active` changes, true to false, with its payout's cancel or return |
| `payout_files` | ledger, currency, payout date, sequence, format version, count, total, SHA-256, creator, time | unique per ledger, currency, date and sequence; immutable; totals equal the member payouts (`LL154`) |
| `payout_events` | payout transitions, with the outbox row each one writes | append-only; every row has its outbox event at commit (`LL123`) |

Views read by payouts: `merchants_view` and `merchant_payable_movements_view` (payments: each
posted card capture, wallet capture, wallet fee and refund with the signed amount it moved on the
payable), `settled_items_view`, `business_calendars_view` and `calendar_holidays_view`
(settlement), `transaction_entries_view` and `account_balances_view` (ledger). The runtime role
has `SELECT` on each and no other privilege.

### Payout flow

```mermaid
flowchart TD
    trigger["Scheduler (after assemble-after) or POST /v1/payout-jobs"] --> joblock{"Session advisory lock: ledger, currency, date"}
    joblock -- taken --> running["PAYOUT_JOB_RUNNING"]
    joblock -- acquired --> assembly
    subgraph assembly["payoutAssemblyJob: one transaction per merchant"]
        due["Merchant due on the date (schedule, calendar)"] --> mlock["Merchant advisory lock"]
        mlock --> items["Eligible items in no active payout (views)"]
        items --> decide{"Enabled, sum > 0, >= minimum, payable funds it?"}
        decide -- no --> carry["Carry forward (counter by reason)"]
        decide -- yes --> create["Insert payout CREATED and items; post PAYOUT; outbox PayoutCreated"]
    end
    assembly --> file
    subgraph file["payoutFileJob: one transaction"]
        lockp["Lock CREATED payouts of the date FOR UPDATE"] --> render["Render LLPAYOUT-1 deterministically; write atomically"]
        render --> record["Insert payout_files with SHA-256; payouts CREATED -> SUBMITTED; outbox PayoutSubmitted"]
    end
    file --> bank["Bank (simulator) answers with a status file"]
    bank --> outcome["Status file reconciled (or POST /v1/payouts/{id}/paid, /returned)"]
```

### Payout state machine

```mermaid
stateDiagram-v2
    [*] --> CREATED: assembly (posts PAYOUT)
    CREATED --> SUBMITTED: file job
    CREATED --> CANCELED: cancel (posts PAYOUT_REVERSAL, releases items)
    SUBMITTED --> PAID: bank paid (no posting)
    SUBMITTED --> RETURNED: bank returned (posts PAYOUT_REVERSAL, releases items)
    PAID --> [*]
    RETURNED --> [*]
    CANCELED --> [*]
```

### Money flow

```mermaid
flowchart LR
    capture["Card capture"] --> recv[("Processor receivable")]
    capture --> payable[("Merchant payable")]
    recv -- "SETTLEMENT (batch closed)" --> clearing[("Settlement clearing")]
    clearing -- "BANK_DEPOSIT (matched statement line)" --> bank[("Bank cash")]
    payable -- "PAYOUT: DR payable, CR in transit" --> transit[("Payouts in transit")]
    transit -- "PAYOUT_REVERSAL on cancel or return" --> payable
    transit -- "PAYOUT_CLEARED (matched statement line)" --> bank
```

A card item becomes payable only once its settlement batch is closed; a wallet item after the
merchant's wallet hold. `PAID` posts nothing: the amount stays in transit until the bank statement
that shows the cash leaving is reconciled, as settlement cash waits for the statement that shows it
arriving.

### Simulator bank

The processor simulator includes a bank (`POST /admin/payout-files`, or the
`:processor-simulator:processPayoutFile` Gradle task) that validates an `LLPAYOUT-1` file (every
line, the trailer count, total and checksum) and answers with an `LLPAYOUTSTATUS-1` status file.
Outcomes are planted per payout from a seed and per-outcome rates: `RETURNED_ACCOUNT_CLOSED`,
`RETURNED_INVALID_DESTINATION`, `AMOUNT_ALTERED`, `MISSING`, `UNKNOWN_EXTRA` and `DUPLICATE_LINE`,
each written to a JSON Lines ground-truth file (`"synthetic": true`). The same seed and file give
the same output. Ledgerline ingests status files through [reconciliation](#reconciliation).

## Reconciliation

The `reconciliation` module (`com.ledgerline.reconciliation`: `domain`, `application`,
`persistence`) ingests settlement reports, payout status files and bank statements, reconciles
them against Ledgerline's records, recognizes bank cash for matched statement lines and keeps the
break register ([ADR-0037](adr/0037-inbound-file-ingestion.md),
[ADR-0038](adr/0038-matching-and-break-model.md), [ADR-0039](adr/0039-bank-cash-recognition.md),
[RECONCILIATION.md](api/RECONCILIATION.md)). It posts only through
`ledger.application.BankPostings`, drives payout outcomes only through the payouts application
service, and reads settlement, payments and payout data only through their views.

### Reconciliation tables and views

| Object | Contents | Rules |
|---|---|---|
| `inbound_files` | kind, source, ledger, bytes, SHA-256, parsed header and trailer fields, status, reject reason, times, receiving API key | SHA-256 unique; content and identity immutable; `RECEIVED -> PARSED -> RECONCILED`, or `REJECTED`; never deleted (`LL160`); `RECONCILED` and `REJECTED` need their event (`LL162`) |
| `settlement_report_lines`, `payout_status_lines`, `bank_statement_lines` | the staged lines of a file, with their single classification and match | inserted only while the file is `RECEIVED`; classified once while it is `PARSED`; never deleted (`LL160`); one line per matched item, batch deposit and payout debit (partial unique indexes) |
| `reconciliation_breaks` | ledger, currency, file kind, kind, file, line, subject, expected and actual amounts, dedupe key, status, resolution, note, adjustment | one per dedupe key; opened `OPEN`, resolved once (`LL160`); a write-off names a posted adjustment of bank cash (`LL160`); each transition needs its event (`LL162`) |
| `reconciliation_expectations` | settlement items, batch deposits and payout debits that were due and absent | `PENDING -> BREAK or CLEARED`, once (`LL160`) |
| `reconciliation_events` | file outcomes and break transitions, with their outbox rows | append-only; every row has its outbox event (`LL123`) |
| `reconciliation_settings` | per ledger: `require_reconciled_settlement` | never deleted |
| `reconciliation_match_candidates` | per `AMBIGUOUS_MATCH` break: ranked candidates with pass, subject type, subject ids, score and rule set version | inserted with the break; immutable; never deleted (`LL160`) |

Every classification, match, candidate and break row carries `rule_set_version`.

The `approvals` module (`com.ledgerline.approvals`) owns the maker-checker tables
([ADR-0042](adr/0042-maker-checker-approvals.md)):

| Object | Contents | Rules |
|---|---|---|
| `approval_requests` | ledger, action, payload (JSON), reason, break and candidate, requester, status, expiry, decision, executed transaction or matched line | `CHECK (decided_by <> requested_by)`; transitions `PROPOSED -> APPROVED -> EXECUTED`, `PROPOSED -> REJECTED or EXPIRED`, immutable after (`LL171`); never `APPROVED` at commit and executed only with its effect (`LL171`); one live request per break |
| `approval_events` | one row per request status, with its outbox event (`ApprovalRequested`, `ApprovalDecided`) | append-only; every status needs its event (`LL162`) |
| `approval_policy` | the time from which protected adjustments and write-offs must reference an approval | one row, immutable |
| `approval_requests_view` | published request identity, status, subject and effect | read by ledger and reconciliation checks |

An `ADJUSTMENT` touching bank cash, settlement clearing, payouts in transit or a merchant payable
must be the effect of an executed approval (`ledger_transactions_protected_adjustment`, `LL170`),
as must a `WRITTEN_OFF` or `MATCHED_MANUALLY` break and a manually matched line (`LL170`).

Bank transactions (`BANK_DEPOSIT`, `PAYOUT_CLEARED`, `BANK_FEE`) are checked at commit by
`check_bank_transaction`: each belongs to exactly one matched line of its ledger, moves exactly the
line's amount between bank cash and the right counter account, and has the line's kind (`LL161`).

### Ingestion and matching flow

```mermaid
flowchart TD
    upload["POST /v1/ledgers/{id}/inbound-files or directory poller"] --> sha{"SHA-256 registered?"}
    sha -- "yes, this ledger" --> existing["Return the existing file (job resumed if unfinished)"]
    sha -- "yes, other ledger" --> refuse["422 INVALID_INBOUND_FILE"]
    sha -- no --> register["Insert inbound_files RECEIVED"]
    register --> job["Spring Batch job (file id), session advisory lock per file"]
    job --> parse{"Whole-file validation"}
    parse -- fails --> rejected["REJECTED with reason; nothing staged; InboundFileIngested"]
    parse -- passes --> staged["Stage lines unclassified; PARSED"]
    staged --> reconcile["One transaction: classify every line in file order"]
    reconcile --> kinds{"File kind"}
    kinds -- settlement report --> sr["Key: processor idempotency key -> settlement item"]
    kinds -- payout status --> ps["Key: payout id within the named payout file"]
    kinds -- bank statement --> bs["Key: STL:integration:date, PAYOUT:id, FEE (CSV or camt.053 subset)"]
    sr --> breaks["Matched, or one break per finding"]
    ps --> outcome["Matching line: payout outcome service (PAID, RETURNED)"]
    ps --> breaks
    bs --> post["Matched line: BANK_DEPOSIT, PAYOUT_CLEARED or BANK_FEE"]
    bs --> degraded["Reference leads nowhere: composite and many-to-one passes"]
    sr --> degraded
    degraded --> unique{"Mutually unique composite candidate?"}
    unique -- yes --> post
    unique -- "candidates, not unique" --> ambiguous["AMBIGUOUS_MATCH break with stored candidates; no money moves"]
    unique -- "no candidate" --> breaks
    bs --> breaks
    breaks --> expect["Absent subjects: pending expectations; past the grace period: missing breaks"]
    expect --> cash["Bank statements: closing balance against bank cash"]
    cash --> done["RECONCILED; events through the outbox"]
```

### Break state machine

```mermaid
stateDiagram-v2
    [*] --> OPEN: finding (one per dedupe key)
    OPEN --> RESOLVED: AUTO_TIMING (system, TIMING only)
    OPEN --> RESOLVED: MATCHED_LATER (system, later evidence)
    OPEN --> RESOLVED: WRITTEN_OFF (bank breaks, executed WRITE_OFF approval)
    OPEN --> RESOLVED: MATCHED_MANUALLY (ambiguous bank line, executed MANUAL_MATCH approval)
    OPEN --> RESOLVED: EXTERNAL_FIX or FALSE_POSITIVE (admin, with a note)
    RESOLVED --> [*]
```

### Approval state machine

```mermaid
stateDiagram-v2
    [*] --> PROPOSED: proposal (ledger:admin)
    PROPOSED --> APPROVED: second key (ledger:approve), before expiry
    APPROVED --> EXECUTED: effect posted in the same transaction
    PROPOSED --> REJECTED: second key
    PROPOSED --> EXPIRED: expiry job, after time to live
    EXECUTED --> [*]
    REJECTED --> [*]
    EXPIRED --> [*]
```

A failed execution rolls back the approval with it, leaving the request `PROPOSED`.

### Full money flow

```mermaid
flowchart LR
    capture["Card capture"] --> recv[("Processor receivable")]
    capture --> payable[("Merchant payable")]
    recv -- "SETTLEMENT (batch closed)" --> clearing[("Settlement clearing")]
    clearing -- "BANK_DEPOSIT: deposit line matches the batch net" --> bank[("Bank cash")]
    payable -- "PAYOUT (assembly)" --> transit[("Payouts in transit")]
    transit -- "PAYOUT_CLEARED: debit line matches a PAID payout" --> bank
    bank -- "BANK_FEE: fee line matches a fee rule" --> fees[("Bank fee expense")]
```

Clearing holds closed batch nets less matched deposits, in transit holds live payouts less cleared
ones, and bank cash holds exactly the matched lines plus any write-off adjustments; the verifier
checks all three.

### Simulator bank statements

The processor simulator also writes `LLBANKSTMT-1` statements (`POST /admin/bank-statements`)
from its own records: per settlement date the net each processor owes, the payouts the bank paid,
and an agreed fee. Discrepancies are planted per deposit or payout from a seed and per-kind rates
(`MISSING_DEPOSIT`, `DEPOSIT_AMOUNT_MISMATCH`, `SPLIT_DEPOSIT`, `LATE_DEPOSIT`, `UNKNOWN_CREDIT`,
`MISSING_PAYOUT_DEBIT`, `PAYOUT_DEBIT_AMOUNT_MISMATCH`, `DUPLICATE_LINE`, `UNEXPLAINED_FEE`) and
written to a JSON Lines ground-truth file. The same statement is also written as a camt.053
subset document. References of undisturbed lines can be degraded from a separate seeded stream
(`DROPPED`, `TRUNCATED`, `TYPO`, and `MERGED` for two deposits booked as one line), with their true
subjects in a separate label file.

## HTTP API

Versioned under `/v1`; the contract is [docs/api/openapi.yaml](api/openapi.yaml), generated by
springdoc and checked against the running application by `OpenApiSpecIT`.

| Method and path | Scope | Purpose |
|---|---|---|
| `POST /v1/ledgers` | `ledger:admin` | Create a ledger with the chart-of-accounts template |
| `GET /v1/ledgers/{ledgerId}/accounts` | `ledger:read` | List accounts |
| `GET /v1/accounts/{accountId}` | `ledger:read` | One account |
| `GET /v1/accounts/{accountId}/balance` | `ledger:read` | Current balance, or as of `asOfVersion` or `asOfEffective` (not both) |
| `GET /v1/accounts/{accountId}/entries` | `ledger:read` | Entries by ascending account version; keyset pagination with `limit` (at most 500) and an opaque `cursor` |
| `POST /v1/ledgers/{ledgerId}/accounts` | `ledger:admin` | Create an account and its balance row, optionally with `systemRole: FX_POSITION`; a duplicate code is 409 `DUPLICATE_ACCOUNT_CODE`, a second FX position account for a currency 409 `DUPLICATE_SYSTEM_ROLE` |
| `POST /v1/ledgers/{ledgerId}/transactions` | `ledger:post` | Post a balanced `STANDARD` or `ADJUSTMENT` transaction; `Idempotency-Key` required |
| `GET /v1/transactions/{transactionId}` | `ledger:read` | One transaction with its entries, kind and links |
| `POST /v1/transactions/{transactionId}/reversal` | `ledger:post` | Reverse a posted transaction; `Idempotency-Key` required |
| `POST /v1/ledgers/{ledgerId}/holds` | `ledger:post` | Authorize a hold; `Idempotency-Key` required |
| `GET /v1/holds/{holdId}` | `ledger:read` | One hold |
| `POST /v1/holds/{holdId}/capture` | `ledger:post` | Capture up to the authorized amount, once; `Idempotency-Key` required |
| `POST /v1/holds/{holdId}/release` | `ledger:post` | Release an authorized hold; `Idempotency-Key` required |
| `POST /v1/ledgers/{ledgerId}/periods` | `ledger:admin` | Open an accounting period |
| `GET /v1/ledgers/{ledgerId}/periods` | `ledger:read` | List periods |
| `GET /v1/periods/{periodId}` | `ledger:read` | One period, with closing balances once closed |
| `POST /v1/periods/{periodId}/close` | `ledger:admin` | Close a period and record closing balances |
| `POST /v1/ledgers/{ledgerId}/fx-conversions` | `ledger:post` | Convert between two accounts of different currencies at a given rate; `Idempotency-Key` required |
| `GET /v1/fx-conversions/{conversionId}` | `ledger:read` | One conversion record |
| `GET /v1/ledgers/{ledgerId}/fx-positions` | `ledger:read` | Posted balance of each FX position account, per currency |
| `GET /v1/ledgers/{ledgerId}/trial-balance` | `ledger:read` | Posted net per currency |
| `POST /v1/ledgers/{ledgerId}/verification-runs` | `ledger:admin` | Run the invariant verifier now |
| `GET /v1/verification-runs/{runId}` | `ledger:admin` | A recorded verification run |

- Money is a decimal string in major units plus a currency code; JSON numbers are rejected
  ([ADR-0009](adr/0009-api-money-representation.md)).
- Request bodies reject unknown properties, duplicate keys, trailing content and type coercion.
  Limits: 64 KiB per body (413), 100 entries, description 500 characters, external reference 128
  characters, metadata a JSON object of at most 4 KiB.
- Errors are RFC 9457 `application/problem+json` with a stable `code`: 400 malformed or invalid,
  401 unauthenticated or invalid key, 403 missing scope, 404 not found or outside the key's ledger,
  409 a conflict with the resource's current state (`DUPLICATE_ACCOUNT_CODE`, `PERIOD_OVERLAP`,
  `PERIOD_BEFORE_CLOSED_PERIOD`, `PERIOD_ALREADY_CLOSED`, `PERIOD_CLOSE_OUT_OF_ORDER`,
  `PERIOD_NOT_ENDED`, `HOLD_NOT_AUTHORIZED`, `HOLD_EXPIRED`, `TRANSACTION_ALREADY_REVERSED`,
  `DUPLICATE_SYSTEM_ROLE`),
  413 body too large, 422 ledger rule violations (including `IDEMPOTENCY_KEY_REUSED`), 503 when
  transient lock failures persist after retries.
- Entry pagination keys on `account_version`, which is safe for keyset paging: versions are
  assigned under the balance row lock, so a lower version always commits before a higher one and
  no page boundary can be skipped by a later commit. `booking_seq` has no such guarantee.

## Authentication and authorization

Stateless API keys ([ADR-0011](adr/0011-api-key-authentication.md)). `ApiKeyAuthenticationFilter`
parses `Authorization: Bearer ll_<keyId>_<secret>`, hashes the secret with SHA-256, compares it in
constant time with the stored hash, and rejects revoked keys. Route rules grant `ledger:read`,
`ledger:post` or `ledger:admin`; a key restricted to one ledger receives 404 for every resource of
another ledger. `/actuator/health` is public and returns only the overall status;
`/actuator/prometheus` needs `ledger:admin`; every other path needs a valid key.

## Idempotent operations

Posting, reversal, FX conversion and the three hold operations share one protocol (`IdempotentExecutor`, retried
by `IdempotentSubmissions`) and one table. The sequence below shows posting; the others differ only
in the operation run between the claim and the completion. The fingerprint covers method and path,
so a key used for one operation is rejected for any other (`IDEMPOTENCY_KEY_REUSED`), and a replay
returns the stored status, body and `Location` header.

```mermaid
sequenceDiagram
    autonumber
    participant C as Client
    participant A as TransactionController
    participant R as IdempotentSubmissions
    participant I as IdempotentExecutor
    participant DB as PostgreSQL
    C->>A: POST /v1/ledgers/{id}/transactions, Idempotency-Key K
    A->>A: validate body, fingerprint = SHA-256(method, path, canonical JSON)
    A->>R: submit(principal, K, fingerprint, command)
    loop at most 3 attempts on 40P01, 40001, 55P03
        R->>I: submit (new transaction, READ COMMITTED)
        I->>DB: SET LOCAL lock_timeout = '5s'
        I->>DB: INSERT idempotency_keys ... ON CONFLICT DO NOTHING RETURNING
        alt row returned: this request owns K
            I->>DB: lock balance rows ORDER BY account_id FOR UPDATE
            I->>DB: insert transaction and entries, update balances
            I->>DB: complete K with transaction id, 201, exact body
            I->>DB: COMMIT (deferred checks: balancing, K completed)
            I-->>R: fresh response
        else no row: K already committed
            I->>DB: read stored fingerprint and response
            alt same fingerprint
                I-->>R: stored response, replayed
            else different fingerprint
                I-->>R: IDEMPOTENCY_KEY_REUSED
            end
        end
    end
    R-->>A: outcome
    A-->>C: 201 with Idempotent-Replayed false or true, or 422, or 503
```

A request whose key is held by another in-flight transaction waits on the unique index (step 4)
until that transaction ends, bounded by `lock_timeout`. A failed or rejected request rolls back its
claim with everything else, so only committed successes consume a key
([ADR-0010](adr/0010-idempotency-semantics.md)). Retries happen outside the transaction, each
attempt being a complete new transaction.

## Invariant verifier

`VerificationService.run(ledgerId)` executes every check inside one `READ ONLY, REPEATABLE READ`
transaction, so all checks see the same snapshot even while postings commit
([ADR-0012](adr/0012-verifier-snapshot-isolation.md)):

| Check | Invariant |
|---|---|
| Posted and pending trial balance per currency is zero | INV-06 |
| Each balance row equals its entry totals (posted and pending sums); its version equals the number of entries plus the number of discarded entries, and is at least the highest entry version | INV-03 |
| No no-negative account has a negative available balance | INV-04 |
| Each transaction has at least two entries, a debit and a credit, and nets to zero per currency and status | INV-01 |
| Each idempotency key is completed and references its result in the same ledger, created by the same API key: the transaction for posting, reversal, hold authorization and capture and FX conversion, the hold (closed by that key) for a release | INV-05 |
| Each posted transaction has a principal | INV-15 |
| Each hold agrees with its authorization (status, kind, exact pending or discarded entries) and, once captured, with its capture transaction; captured never exceeds authorized | INV-07 |
| Each reversal mirrors its target's posted entries, its target is posted and not a reversal, and no transaction is reversed twice | INV-08 |
| No posted transaction is effective inside a closed period with `created_at` after `closed_at` | INV-12 |
| Each closed period's closing balances equal the posted entry sums before its end | INV-12 |
| Each captured card payment has a posted `PAYMENT_CAPTURE` transaction whose lines are exactly gross to the processor receivable, net to the merchant payable and fee to fee revenue | INV-17 |
| No payment that is not captured records a capture or fee transaction; every payment transaction is recorded by a captured payment; no wallet hold exists for a payment that was never authorized; every authorized or captured card payment has a successful processor answer for that operation | INV-16 |
| Every attempt went to the payment's processor; at most one request is pending per payment | INV-18 |
| Each wallet payment agrees with its hold (accounts, amount, the hold owned by payments); a positive fee has its `PAYMENT_FEE` transaction moving exactly the fee; no payment-owned hold exists without its payment | INV-19 |
| Each wallet payment's status equals its hold's state: authorized with authorized, expired with expired, captured or refunded with captured, canceled with released | INV-25 |
| Refunds that have not failed never exceed the captured amount; only captured payments have refunds; the payment status is the one derived from its succeeded refunds | INV-21 |
| Each succeeded refund has exactly one posted `REFUND` transaction with the refund's lines (card: merchant payable to processor receivable; wallet: merchant payable to the wallet); every `REFUND` transaction is recorded by a succeeded refund | INV-22 |
| Each `FX_CONVERSION` transaction has exactly one record and each record a conversion transaction; both FX position accounts exist; the four posted legs match the record; the unrounded amount is the exact product; target plus residual is the unrounded amount with a residual of at most 0.5; the target is its HALF_EVEN rounding (computed independently of the trigger) | INV-13 |
| No source transaction is in more than one active payout item | INV-39 |
| Each payout's amount is positive and with its item count equals its items, which are all active while the payout is live and all inactive once it is canceled or returned; its `PAYOUT` transaction has the payout's lines and its reversal mirrors it; every `PAYOUT` and `PAYOUT_REVERSAL` transaction belongs to a payout | INV-40 |
| Each merchant's payable equals its payment movements plus its other posted movements less its live payouts | INV-41 |
| Each payouts in transit account equals the live payouts of its ledger and currency less those whose bank debit is matched | INV-42 |
| Each payout file's count and total equal its member payouts | INV-43 |
| Each settlement clearing account equals the nets of the closed batches of its ledger and currency less the matched deposits | INV-44 |
| Each bank cash account's movements from bank transactions equal the matched statement lines | INV-45 |
| Each bank transaction belongs to exactly one statement line and moved exactly its amount | INV-46 |
| No settlement item, batch deposit or payout debit is matched by more than one line | INV-47 |
| Every staged line of a reconciled file is classified; a rejected file has no staged lines | INV-48 |

Runs are recorded in `verification_runs` with counts, the isolation level used and up to 100
violations per check. The verifier raises `statement_timeout` for its own transaction
(`ledgerline.verification.statement-timeout`, default 5 minutes) above the 30 s connection
default. They run on demand through the API and on a schedule
(`ledgerline.verification.schedule.*`, default every 5 minutes after a 1 minute delay); a sweep
visits the newest ledgers first and verifies ledgers created during the sweep before the rest. The gauge
`ledger_invariant_violations{ledger}` holds the violation count of each ledger's latest run.
Runs also record warnings, which break no invariant but need a person. Violations stay reserved
for invariants the system itself guarantees; a warning is a review item with a severity:

| Review item | Where it is reported | Severity |
|---|---|---|
| A callback contradicting a recorded definite outcome (`callback_needs_review`, `CONFLICT`) | The verifier run of the payment's ledger | CRITICAL |
| A failed authorization whose fence is unconfirmed after `ledgerline.payments.verification.fence-warning`, default 15 minutes (`fence_not_confirmed`) | The verifier run of the payment's ledger | HIGH |
| A callback matching no payment after its retry window (`callback_needs_review`, `UNMATCHED`) | `GET /v1/processor-integrations/{code}/review-items` | HIGH |
| A callback still unprocessed after `ledgerline.payments.verification.callback-pending-warning`, default 5 minutes (`callback_needs_review`, `PENDING`) | The integration's review items (or the payment's ledger once matched) | MEDIUM |
| A payment in flight for longer than the recovery threshold (`payment_in_flight_overdue`, `OVERDUE`) | The verifier run of the payment's ledger | MEDIUM |
| A payment in flight for longer than `ledgerline.payments.verification.in-flight-escalation`, default 2 hours, which must exceed the recovery threshold (`payment_in_flight_overdue`, `ESCALATED`) | The verifier run of the payment's ledger | HIGH |
| A payout submitted longer than `ledgerline.payouts.submitted-overdue-threshold`, default 3 days, without an outcome (`payout_submitted_overdue`) | The verifier run of the payout's ledger | HIGH |
| An enabled merchant with eligible items that a payout date should have paid more than `ledgerline.payouts.eligible-overdue-threshold`, default 2 days, ago (`payout_items_overdue`) | The verifier run of the merchant's ledger | HIGH |

Reconciliation adds these review items, all HIGH except the last: a closed batch that moved money
without a matched deposit after `ledgerline.reconciliation.deposit-overdue-threshold`, default 3
days (`deposit_not_reconciled`); a `PAID` payout without a matched debit after
`payout-debit-overdue-threshold`, default 3 days (`payout_debit_not_reconciled`); a break open
longer than `break-age-threshold`, default 7 days (`reconciliation_break_overdue`); any open
`CASH_BALANCE_DIFFERENCE` break (`cash_balance_difference`); and bank cash moved by anything other
than bank transactions or adjustments, for a ledger and currency with at least one reconciled
bank statement (`bank_cash_other_movements`, MEDIUM). Wallet top-ups funded from bank cash are such
movements: they are not reconciled against the bank yet (see KNOWN_LIMITATIONS).

The gauge `ledger_review_items{severity}` counts the open review items of each severity across the
database, from one query reused for `ledgerline.review-items.cache` (default 15 s). Alert
conditions are in [OPERATIONS.md](OPERATIONS.md).

## Metrics

Exposed at `/actuator/prometheus` (admin scope). Tags are bounded: outcomes, SQLSTATE codes, constraint
names and, for the verifier gauge, ledger ids; never account ids, keys or tokens.

| Metric | Type | Tags |
|---|---|---|
| `ledger_posting_duration_seconds` | timer | `operation` (post_transaction, reverse_transaction, authorize_hold, capture_hold, release_hold, convert_fx); `outcome`: posted, replayed, rejected, key_reused, retries_exhausted, error |
| `ledger_posting_lock_wait_seconds` | timer | none |
| `ledger_posting_attempts_total` | counter | none |
| `ledger_posting_retries_total` | counter | `sqlstate` |
| `ledger_idempotency_replays_total` | counter | none |
| `ledger_idempotency_key_reuse_rejections_total` | counter | none |
| `ledger_verification_duration_seconds` | timer | `status` |
| `ledger_verification_violations_total` | counter | none |
| `ledger_invariant_violations` | gauge | `ledger` |
| `ledger_review_items` | gauge | `severity` (CRITICAL, HIGH, MEDIUM) |
| `ledger_holds_expired_total` | counter | none |
| `ledger_payments_outcomes_total` | counter | `method`, `status` |
| `ledger_payments_processor_calls_seconds` | timer | `processor` (processor code), `operation`, `kind` (send or inquiry), `outcome` |
| `ledger_payments_unknown` | gauge | none (payments in an unknown state) |
| `ledger_payments_unknown_oldest_age_seconds` | gauge | none |
| `ledger_payments_resolutions_total` | counter | `result` (`RESOLVED`, `WAITING`, `RESENT`, `FAILED_NO_RECORD`, `INCONCLUSIVE`, `DEFERRED`, `FENCED`, `FENCE_RETRY`, `FENCE_REJECTED`, `CALLBACK`) |
| `ledger_payments_recovered_total` | counter | none (interrupted requests moved to unknown) |
| `ledger_payments_refunds_total` | counter | `method`, `status` (refund status reached) |
| `ledger_payments_refunds_unknown` | gauge | none (refunds of unknown outcome) |
| `ledger_payments_callbacks_total` | counter | `processor` (codes with a configured secret), `status` (`APPLIED`, `NO_OP`, `CONFLICT`, `UNMATCHED`, `DUPLICATE`, `PENDING`) |
| `ledger_payments_callbacks_rejected_total` | counter | `reason` (`BAD_SIGNATURE`, `STALE_TIMESTAMP`, `MALFORMED`, `TOO_LARGE`) |
| `resilience4j_circuitbreaker_*` | gauges and counters | `name` (processor id for operations, `<processor id>:inquiry` for status inquiries), `state` or `kind` |
| `ledger_balance_repairs_total` | counter | none |
| `ledger_database_backstop_rejections_total` | counter | `constraint` (constraint name or trigger SQLSTATE), `mapped` (`true` if translated to a ledger error, `false` if returned unchanged) |
| `ledger_webhooks_deliveries_created_total` | counter | `event_type` |
| `ledger_webhooks_deliveries_total` | counter | `event_type`, `outcome` (`succeeded`, `retry`, `failed`, `canceled`), one per finished attempt |
| `ledger_webhooks_delivery_latency_seconds` | timer | `result` (`2xx`, `3xx`, `4xx`, `5xx`, `error`) |
| `ledger_webhooks_delivery_attempts` | summary | none (attempts per completed delivery) |
| `ledger_webhooks_backlog_due` | gauge | none (deliveries due now) |
| `ledger_webhooks_backlog_oldest_due_age` | gauge | none (seconds the oldest due delivery has waited) |
| `ledger_webhooks_endpoints_disabled_total` | counter | `reason` (`gone`, `failing`) |
| `ledger_webhooks_lease_expirations_total` | counter | none (deliveries claimed again after a lease expired: a possible duplicate send) |
| `ledger_webhooks_lease_lost_total` | counter | none (attempt results recorded after another worker took over) |
| `ledger_webhooks_ssrf_rejections_total` | counter | `stage` (`registration`, `send`), `reason` (address class or URL rule) |
| `ledger_webhooks_redirects_refused_total` | counter | none |
| `ledger_reconciliation_files` | gauge | `kind`, `status` |
| `ledger_reconciliation_breaks_open` | gauge | `kind`, `age` (bucket) |
| `ledger_reconciliation_unmatched_cash_minor` | gauge | none (absolute amount of statement lines in open breaks) |
| `ledger_reconciliation_files_finished_total` | counter | `kind`, `status` |
| `ledger_reconciliation_lines_matched_total` | counter | `kind` |
| `ledger_reconciliation_breaks_opened_total` | counter | `kind` |
| `ledger_reconciliation_breaks_resolved_total` | counter | `kind`, `resolution` |
| `ledger_reconciliation_cash_postings_total` | counter | `kind`, `currency` |
| `ledger_reconciliation_job_executions_total` | counter | `status` |

The `ledger_posting_*` and `ledger_idempotency_*` metrics cover every idempotent operation, not
only transaction posting; their names are kept for continuity.

## Deployment view

Two runnable images are built from the repository root, each from a multi-stage Dockerfile
(ADR-0044): `ledger-service` (`ledger-service/Dockerfile`) and `processor-simulator`
(`processor-simulator/Dockerfile`, which also runs as the test webhook receiver when
`SIMULATOR_ROLE=webhook-receiver`). Both run on a digest-pinned Temurin 21 JRE as uid 10001, with
a container-aware heap, a health check and all configuration from the environment.

`docker/compose.yaml` alone starts PostgreSQL, Kafka and the Schema Registry for local development
with the application run from Gradle. With `docker/chaos/compose.chaos.yaml` on top (profile
`chaos`), the whole system runs from the images, and every connection from the application to a
dependency passes through Toxiproxy so that faults can be injected per path:

```mermaid
flowchart LR
  subgraph clients[Test JVM]
    W[Workload driver and oracle]
  end
  subgraph topo[Compose project ledgerline-chaos]
    A1[ledger-service app-1]
    A2[ledger-service app-2, profile chaos-ha]
    T[Toxiproxy]
    PG[(PostgreSQL 18, WAL archiving)]
    K[Kafka 4, KRaft]
    SR[Schema Registry]
    SA[simulator-a]
    SB[simulator-b]
    R[webhook receiver]
    WA[(wal-archive volume)]
    BB[(base-backups volume)]
  end
  W -->|HTTP API| A1
  W -->|superuser SQL, admin APIs, docker kill| topo
  A1 & A2 --> T
  T --> PG
  T --> K
  T --> SR
  T --> SA
  T --> SB
  T --> R
  SA & SB -->|signed callbacks| A1
  PG --> WA
  PG --> BB
```

PostgreSQL archives WAL with `basic_archive` to its own volume, and base backups go to another
volume (ADR-0045). The backup drill starts a separate PostgreSQL container from those volumes and,
for verification, an application instance (`app-restore`, profile `chaos-restore`) with its relay,
consumers, dispatcher and jobs disabled. PostgreSQL and Kafka are single nodes; there is no
replica or broker cluster. The fault-injection approach is described in ADR-0043 and
[TESTING_STRATEGY](TESTING_STRATEGY.md#fault-injection-and-recovery); recovery procedures are in
[OPERATIONS](OPERATIONS.md#failure-recovery).

## Planned evolution

Not built. This section records the direction approved in
[ADR-0017](adr/0017-scope-expansion-to-payments-infrastructure.md); each part is designed and
documented in detail when it is implemented.

- **Further bank formats**: BAI2 and NACHA, beyond the synthetic formats and the camt.053 subset.
- **Operations and cloud** (P11 to P15): merchant platform and treasury, an operations console,
  observability, an Azure deployment with Terraform and CI/CD, and an optional read-only assistant.

The ledger stays the only writer of money: every new module posts through the ledger's
application services.

## Current state

Implemented: the ledger core, holds, reversals and adjustments, accounting periods, FX conversion
at a caller-supplied rate, payment orchestration over simulated processors, balance rebuild, the event backbone (transactional outbox, single-leader relay to Kafka with Avro
schemas in a Schema Registry, idempotent consumers with dead-letter replay, and the merchant
activity projection), signed merchant webhooks with encrypted secrets, retries and SSRF
protection, settlement batches with a business calendar and processor fees on Spring Batch,
merchant payouts with deterministic instruction files and payout webhooks, file ingestion and
reconciliation of settlement reports, payout status files and bank statements with bank cash
recognition and a break register, a camt.053.001.08 subset, matching of degraded references with
an ambiguity queue, maker-checker approvals, container images with a fault-injection topology and a
backup and point-in-time restore drill, the `/v1`
API, API-key security, idempotent operations with bounded retry, the invariant verifier, metrics,
connection timeout defaults, the startup check of the runtime database role, and the Actuator
`health` (overall status only), `info` and `prometheus` endpoints. The other modules in
the module table contain no code yet.
