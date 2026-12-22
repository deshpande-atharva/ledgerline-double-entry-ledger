# Changelog

All notable changes to this project are documented in this file. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- Money and currency value types: `long` minor units, overflow-checked arithmetic, and parsing
  that rejects precision beyond the currency exponent.
- Ledger schema (migrations V2 to V4): currencies, ledgers, accounts, transactions, entries and
  account balances, with explicit per-table grants to the runtime role.
- Database enforcement of transaction balancing (deferred constraint triggers), entry and
  transaction immutability, entry currency and ledger membership (composite foreign keys), and a
  no-negative available-balance check.
- Posting engine with validation, ordered row locking at Read Committed, no-negative checks,
  append-only entries and materialized balance updates in one transaction.
- Balance queries: current, as of account version, as of effective time, trial balance and
  balance drift.
- Payments-platform chart-of-accounts template and ledger setup service.
- ArchUnit module boundary rules, jqwik property tests, database-level invariant tests,
  privilege tests and concurrency smoke tests.
- Integration-test guard that refuses to run against any database other than the test container.
- Apache License 2.0.
- Gradle multi-project build (Kotlin DSL, version catalog, wrapper 9.9.4) with a Java 21
  toolchain, Spotless formatting, and separate `test` and `integrationTest` suites.
- `ledger-service` Spring Boot 4.1.4 application with Spring JDBC, Flyway, validation and
  Actuator (`health` and `info` only).
- Docker Compose environment with PostgreSQL 18.7 bound to localhost on a configurable port, and
  an initialisation script creating the `ledgerline` database, the `ledgerline_owner` migration
  role and the least-privilege `ledgerline_app` runtime role.
- Flyway baseline migration `V1__baseline.sql` creating `ledger.schema_info`.
- Startup check that fails when the application datasource cannot connect or connects as a
  superuser.
- Integration tests against PostgreSQL 18 via Testcontainers covering server version, migration
  history, role identity and privileges, denied DDL and mutation, Actuator endpoints and startup
  failure modes.
- Documentation: product requirements, engineering invariants, system architecture, domain
  research, testing strategy, known limitations and architecture decision records 0001 to 0007.

### Changed

- The Gradle daemon runs on Java 21, pinned through the daemon JVM criteria.
- `/actuator/health` no longer shows components to anonymous callers.
- The runtime role can only read the Flyway schema history.
