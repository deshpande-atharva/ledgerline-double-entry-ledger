# Testing Strategy

## Principles

- Correctness-critical behaviour is tested against the real dependency. PostgreSQL tests run
  against PostgreSQL 18 in a container; H2 and other in-memory substitutes are not used.
- Invariants are tested at the level where they are enforced. If an invariant is enforced by
  the database, a test proves the database rejects a violation even when application code is
  bypassed.
- Tests are not weakened, skipped or retried to make them pass. A flaky test is a defect to be
  explained.
- Determinism: randomized tests use recorded seeds so failures can be replayed.

## Test suites and commands

| Gradle task | Source set | Contents |
|---|---|---|
| `test` | `src/test` | Unit and property tests. No Docker. |
| `integrationTest` | `src/integrationTest` | Tests needing Docker: Spring context against PostgreSQL, and later Kafka. |
| `check` | all | Formatting check, `test`, then `integrationTest`. |

The integration suite is a separate source set so that slower Docker-heavy suites (for example
Kafka) can run independently of fast unit tests.

## Layers

| Layer | Purpose | Tools | Status |
|---|---|---|---|
| Unit | Pure domain logic: money arithmetic, state machines, matching rules. | JUnit 5, AssertJ | One test (configuration consistency) |
| Property | Invariants over generated inputs: balanced transactions, hold sequences, FX residuals, reconciliation determinism. | jqwik | Planned |
| Integration with real dependencies | Schema, roles and privileges, migrations, repository SQL, API behaviour, triggers and constraints. | Testcontainers (PostgreSQL, later Kafka), Spring Boot test | In place for the foundation |
| Architecture | Module boundaries and dependency rules. | ArchUnit | Planned |
| Concurrency | Contention on hot accounts, duplicate idempotent submissions, racing captures, racing period close. | JUnit with executors and latches against real PostgreSQL | Planned |
| Failure injection | Connection drops, latency, process kills between commit and publish, duplicate and reordered delivery. | Toxiproxy, Testcontainers | Planned |
| Load and performance | Posting throughput and latency under contention; validation of the locking strategy. | k6 | Planned |
| End-to-end UI | Breaks investigation workflows. | Playwright | Planned |

## What the foundation tests prove today

- The database server is PostgreSQL 18 and matches the pinned image.
- Flyway applied the baseline migration successfully, as `ledgerline_owner`.
- The application datasource connects as `ledgerline_app`, which is not a superuser.
- `ledgerline_app` has `SELECT` and `INSERT` on owner-created tables, and is denied `CREATE`,
  `ALTER`, `DROP`, `TRUNCATE`, `UPDATE` and `DELETE` (SQLSTATE 42501).
- The application starts against the database, `/actuator/health` reports `UP` with the `db`
  component `UP`, `/actuator/info` exposes build information, and no other Actuator endpoints
  are exposed.
- Startup fails with a clear error when the runtime password is wrong or when the application is
  configured to connect as a superuser.
- The Compose file and the integration tests use the same PostgreSQL image tag.
