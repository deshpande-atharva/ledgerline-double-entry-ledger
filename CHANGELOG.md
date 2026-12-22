# Changelog

All notable changes to this project are documented in this file. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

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
