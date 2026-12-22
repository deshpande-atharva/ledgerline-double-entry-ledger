# Ledgerline

Ledgerline is a double-entry ledger, settlement and reconciliation service for a payments
platform that does card acquiring and runs a stored-value wallet with holds.

## The problem

Payment systems that keep balances as mutable numbers drift. A retried request is applied twice,
a partial failure leaves one side of a transfer written and the other not, and external events
(captures, refunds, payouts) arrive late or out of order. At settlement time the platform's view
of money no longer matches the processor's payout report or the bank statement, and nobody can
explain the difference.

Ledgerline is designed to address this by:

- deriving every balance from an immutable, append-only double-entry journal;
- making every mutating operation idempotent;
- running end-of-day settlement with explicit cutoffs;
- ingesting processor payout reports (CSV) and bank statements (a documented subset of ISO 20022
  camt.053), and reconciling them against the ledger deterministically, with every difference
  recorded as a classified, auditable break.

See [docs/PRODUCT_REQUIREMENTS.md](docs/PRODUCT_REQUIREMENTS.md) for the full scope and
[docs/SYSTEM_ARCHITECTURE.md](docs/SYSTEM_ARCHITECTURE.md) for the design.

## Status

The ledger core is implemented and tested as a service-layer capability. There is no HTTP API
yet. Implemented:

- money and currency types with integer minor units and exponent-aware parsing;
- ledgers, accounts, transactions, entries and materialized balances in PostgreSQL;
- database-enforced balancing, entry immutability, currency and ledger isolation, and a
  no-negative backstop, which hold even for raw SQL that bypasses the application;
- a posting engine with deterministic row locking and atomic balance updates;
- current and historical balance queries, trial balance and balance-drift checks;
- a payments-platform chart of accounts.

Not built yet: the HTTP API, idempotency keys, holds, reversals, accounting periods, FX,
messaging, settlement, reconciliation, authentication and the UI. See [CHANGELOG.md](CHANGELOG.md) and
[docs/KNOWN_LIMITATIONS.md](docs/KNOWN_LIMITATIONS.md).

## Technology

| Area | Choice |
|---|---|
| Language / runtime | Java 21 (Gradle toolchain) |
| Framework | Spring Boot 4.1 |
| Persistence | PostgreSQL 18, Spring JDBC (`JdbcClient`), Flyway |
| Build | Gradle (Kotlin DSL, version catalog, wrapper) |
| Tests | JUnit Jupiter, AssertJ, jqwik, ArchUnit, Testcontainers |
| Local environment | Docker Compose |

The reasons for these choices are recorded in [docs/adr](docs/adr).

## Prerequisites

- Docker with Docker Compose v2, running. Integration tests use Testcontainers and need a
  reachable Docker daemon.
- A JDK of version 17 or later to launch the Gradle wrapper. The Gradle daemon, compilation and
  tests all run on Java 21; if no Java 21 installation is found, Gradle downloads one.
- No global Gradle installation is needed; use the wrapper.

## Build and test

```sh
./gradlew check            # formatting check, unit tests and integration tests
./gradlew test             # unit tests only
./gradlew integrationTest  # integration tests only (needs Docker)
./gradlew spotlessApply    # format sources
```

Integration tests start a PostgreSQL container from the same pinned image and role
initialisation script as the Compose environment, so they never depend on a locally running
database.

## Run locally

```sh
cp .env.example .env       # local development values; .env is not committed
docker compose -f docker/compose.yaml --env-file .env up -d
./gradlew :ledger-service:bootRun --args='--spring.profiles.active=local'
curl http://localhost:8080/actuator/health
docker compose -f docker/compose.yaml --env-file .env down
```

The `local` profile reads `.env` from the repository root. If port 5432 is already used on your
machine, set `POSTGRES_HOST_PORT` in `.env` to a free port; both Compose and the application use
it. PostgreSQL is bound to `127.0.0.1` only.

`docker compose ... down -v` also deletes the data volume; the role initialisation script runs
again on the next start.

## Database roles

| Role | Used by | Privileges |
|---|---|---|
| `postgres` | container bootstrap only | superuser; never used by the application |
| `ledgerline_owner` | Flyway migrations | owns database `ledgerline` and schema `ledger` |
| `ledgerline_app` | application runtime | `CONNECT`, `USAGE` on `ledger`, `SELECT` and `INSERT` on tables created by the owner; no DDL, no `UPDATE`/`DELETE` unless a migration grants it for a specific table |

Migrations grant each ledger table's privileges explicitly. Journal tables
(`ledger_transactions`, `entries`) are append-only for the runtime role, and only
`account_balances` can be updated. The application refuses to start if its datasource cannot
connect or is connected as a superuser.

## Repository layout

```
ledger-service/            Spring Boot service
  src/main/                application code, configuration, Flyway migrations
  src/test/                unit tests
  src/integrationTest/     integration tests (Testcontainers)
docker/                    Compose file and PostgreSQL initialisation scripts
docs/                      requirements, invariants, architecture, research, ADRs
```

## License

Licensed under the [Apache License, Version 2.0](LICENSE). See [NOTICE](NOTICE).
