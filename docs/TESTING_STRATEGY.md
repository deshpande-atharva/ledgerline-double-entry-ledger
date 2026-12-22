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
| Unit | Pure domain logic: money arithmetic, state machines, matching rules. | JUnit 5, AssertJ | Money, parsing, balance formulas, posting rules |
| Property | Invariants over generated inputs: balanced transactions, hold sequences, FX residuals, reconciliation determinism. | jqwik | Balance math against a naive model (in memory); posting sequences against the real database |
| Integration with real dependencies | Schema, roles and privileges, migrations, repository SQL, API behaviour, triggers and constraints. | Testcontainers (PostgreSQL, later Kafka), Spring Boot test | Ledger schema, triggers, privileges, services |
| Architecture | Module boundaries and dependency rules. | ArchUnit | Ledger layering, money purity, no cycles; integration-test conventions |
| Concurrency | Contention on hot accounts, duplicate idempotent submissions, racing captures, racing period close. | JUnit with executors and latches against real PostgreSQL | Smoke tests for lock ordering and the no-negative rule; full study planned |
| Failure injection | Connection drops, latency, process kills between commit and publish, duplicate and reordered delivery. | Toxiproxy, Testcontainers | Planned |
| Load and performance | Posting throughput and latency under contention; validation of the locking strategy. | k6 | Planned |
| End-to-end UI | Breaks investigation workflows. | Playwright | Planned |

## Test isolation and the container guard

Every integration test extends `PostgresTestSupport`, and every Spring test extends
`SpringIntegrationTest`, which checks before each test that the datasource points at the
Testcontainers-mapped host and port and not at a local PostgreSQL (5432) or the Compose
environment (55432). Tests that start the application directly (jqwik properties) get the same
check. An ArchUnit test (`IntegrationTestConventionsTest`) fails the build if an integration test
does not follow these rules or opens raw JDBC connections outside the support class.

Tests never delete data. Each test creates its own ledger and asserts only on that ledger, so
tests are independent of order and of each other.

## Database-level tests

`LedgerDatabaseInvariantsIT` connects as the schema owner, which has every table privilege, and
uses raw SQL that bypasses the application. A violation must therefore be stopped by a trigger or
constraint, and each test asserts the specific SQLSTATE and message. `LedgerPrivilegesIT` checks
the runtime role's exact table privileges and that it cannot alter history or reference data.

## Property tests

- `BalanceModelProperties` (unit, 300 tries): random accounts on both normal sides and in
  several currencies, random balanced posted and pending transactions; domain balances must equal
  a naive reference computed by signed summation, and the trial balance must be zero.
- `PostingPropertiesIT` (integration, 100 tries, up to 15 operations each): random sequences of
  valid and deliberately invalid postings through `PostingService`. Results must match a reference
  model, including which postings are rejected for insufficient balance; rejected postings must
  leave the database unchanged; at the end balances, every historical version, drift and trial
  balance are checked.

jqwik prints the seed of each run; a failing seed can be replayed with `@Property(seed = "...")`.

## Mutation checks

Tests that guard an invariant are checked by deliberately breaking the guarded mechanism and
confirming the tests fail, for example removing the deferred balance trigger or the `ORDER BY` in
the lock query.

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
