# ADR-0015: Database session timeout defaults

- Status: Accepted
- Date: 2026-12-22

## Context

A test that moved the idempotency key claim into its own transaction (a deliberate mutation)
left the build waiting on a lock for hours: no lock wait, statement or idle transaction had a
bound unless the code set one. Production has the same exposure: a stuck transaction holding a
balance row would block every posting to that account indefinitely.

## Options

1. **`SET LOCAL` in each code path** that may wait. Easy to forget, and does not cover new code.
2. **Hikari `connection-init-sql`** running `SET` statements on each new connection: one extra
   round trip per connection, and a later `RESET ALL` or `DISCARD ALL` would drop the values.
3. **PostgreSQL startup parameters** via the JDBC driver's `options` property
   (`-c lock_timeout=... -c statement_timeout=...`): the server applies them as session defaults
   when the connection is established.
4. **Role-level defaults** (`ALTER ROLE ledgerline_app SET ...`): applies outside the application
   too, but lives in the database and is not visible in the application's configuration.

## Decision

Option 3, configured in `application.yaml` through
`spring.datasource.hikari.data-source-properties.options` from `ledgerline.database.*`:

| Setting | Default |
|---|---|
| `lock_timeout` | 5 s |
| `statement_timeout` | 30 s |
| `idle_in_transaction_session_timeout` | 60 s |

They become the session defaults (so `RESET` returns to them), cost no round trip, and apply only
to the application's pool. Flyway connects separately as the owner role and keeps the server
defaults, so long migrations are not cut off.

Code paths that need different bounds use `SET LOCAL`, which lasts until the end of the
transaction: the idempotent executor sets `lock_timeout` (`ledgerline.posting.lock-timeout`) and
the verifier raises `statement_timeout` to `ledgerline.verification.statement-timeout` (5 minutes)
for its full scan (ADR-0012).

Tests also bound themselves: a JUnit Jupiter default method timeout (5 minutes, 30 minutes for the
concurrency study) and Gradle task timeouts on `test`, `integrationTest` and `concurrencyStudy`.

## Evidence

`DatabaseTimeoutsIT`:

- `SHOW` on an application connection returns `5s`, `30s` and `1min`; on a Flyway owner connection
  `0`, `0` and `0`.
- Inside the verifier's transaction `statement_timeout` is `5min`, and `30s` again afterwards.
- A lock wait with no `SET LOCAL` fails with SQLSTATE 55P03 within the connection default
  instead of waiting indefinitely.

During development the JUnit default timeout ended a test that would otherwise have hung (a race
helper with fewer threads than its latch count).

## Consequences

- A lock wait beyond 5 s surfaces as 55P03, which the posting path retries a bounded number of
  times and then reports as 503.
- A statement over 30 s fails unless its code path raises the limit; new long-running reads must
  do so explicitly.
- A connection idle in a transaction for 60 s is terminated by the server, releasing its locks.

## Revisit when

- Production latency data shows the defaults are too tight or too loose.
- A connection pooler in transaction mode is introduced, where startup parameters may not reach
  the server session.
