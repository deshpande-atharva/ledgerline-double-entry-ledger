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
(`ModuleBoundaryTest`). Modules communicate through explicit Java interfaces in-process; no module reads another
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
| `com.ledgerline.config` | Application configuration (clock, startup role check) | anything; nothing in `ledger` or `shared` depends on it |

Only `ledger.application` uses `ledger.persistence`, only persistence uses the PostgreSQL driver,
nothing depends on `api`, controllers exist only in `api`, the ledger depends on none of the outer
modules, and there are no package cycles.

## Ledger schema

All tables live in schema `ledger`. The ledger tables below are created by migrations V2 to V4;
V5 narrows the runtime role's update privilege on balances; V6 to V8 add attribution, API keys,
idempotency keys and verification runs (see [API and security tables](#api-and-security-tables)).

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
- `idempotency_keys`: the four completion columns are all null (claimed) or all set (completed);
  `transaction_id` is unique, so a transaction is the result of at most one key.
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
| `idempotency_keys` | `SELECT, INSERT`; `UPDATE` on `transaction_id`, `response_status`, `response_body`, `completed_at` only |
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
6. `SET CONSTRAINTS ledger.entries_transaction_balanced, ledger.ledger_transactions_has_entries
   IMMEDIATE`, so the deferred balance triggers run inside the method and a violation is
   translated into a ledger error rather than surfacing from the commit. The idempotency
   completion trigger is deliberately left deferred to commit, because the key is completed after
   the posting returns.

Known database rejections (`LL001` to `LL003`, the no-negative check, duplicate account codes)
are translated to ledger error codes; anything else propagates unchanged.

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
| `POST /v1/ledgers/{ledgerId}/transactions` | `ledger:post` | Post a balanced transaction; `Idempotency-Key` required |
| `GET /v1/transactions/{transactionId}` | `ledger:read` | One transaction with its entries |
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

## Idempotent posting

```mermaid
sequenceDiagram
    autonumber
    participant C as Client
    participant A as TransactionController
    participant R as TransactionSubmissionService
    participant I as IdempotentPostingService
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
| Each balance row equals its entry totals (posted and pending sums), and its version equals both the entry count and the highest entry version | INV-03 |
| No no-negative account has a negative available balance | INV-04 |
| Each transaction has at least two entries, a debit and a credit, and nets to zero per currency and status | INV-01 |
| Each idempotency key is completed and references an existing transaction in the same ledger, posted by the same API key | INV-05 |
| Each posted transaction has a principal | INV-15 |

Runs are recorded in `verification_runs` with counts, the isolation level used and up to 100
violations per check. They run on demand through the API and on a schedule
(`ledgerline.verification.schedule.*`, default every 5 minutes after a 1 minute delay). The gauge
`ledger_invariant_violations{ledger}` holds the violation count of each ledger's latest run.

## Metrics

Exposed at `/actuator/prometheus` (admin scope). Tags are bounded: outcomes, SQLSTATE codes and,
for the verifier gauge, ledger ids; never account ids, keys or tokens.

| Metric | Type | Tags |
|---|---|---|
| `ledger_posting_duration_seconds` | timer | `outcome`: posted, replayed, rejected, key_reused, retries_exhausted, error |
| `ledger_posting_lock_wait_seconds` | timer | none |
| `ledger_posting_attempts_total` | counter | none |
| `ledger_posting_retries_total` | counter | `sqlstate` |
| `ledger_idempotency_replays_total` | counter | none |
| `ledger_idempotency_key_reuse_rejections_total` | counter | none |
| `ledger_verification_duration_seconds` | timer | `status` |
| `ledger_verification_violations_total` | counter | none |
| `ledger_invariant_violations` | gauge | `ledger` |

## Current state

Implemented: the ledger core, the `/v1` API, API-key security, idempotent posting with bounded
retry, the invariant verifier, metrics, the startup check of the runtime database role, and the
Actuator `health` (overall status only), `info` and `prometheus` endpoints. The other modules in
the module table contain no code yet.
