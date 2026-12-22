# Known Limitations

## Functional

- Holds, reversals, accounting periods and FX conversion are not implemented. The schema already
  has the status columns they need, but only `POSTED` transactions are written.
- Historical balance queries cover posted entries only.
- Idempotency keys are retained indefinitely; there is no retention period or purge yet.
- A request rejected with 4xx does not consume its idempotency key, so a later request with the
  same key and a different body is processed instead of rejected as a reuse (by design; see
  ADR-0010).
- API keys have no expiry, rotation endpoint or rate limit; revocation is done in the database.
  Attribution covers transactions, idempotency keys and verification runs; holds, breaks and
  adjustments do not exist yet.
- The verifier checks one ledger at a time and scans all of its entries on every run; its cost
  on large ledgers has not been measured.
- The ledger id is a tag on the `ledger_invariant_violations` gauge, so the number of series grows
  with the number of ledgers.
- The deferred balance trigger re-checks the whole transaction once per inserted entry; its cost
  has not been measured.
- Ordered pessimistic locking has been validated for correctness under concurrency, but not yet
  compared with Serializable-with-retry or optimistic versioning (ADR-0005 remains Proposed).
- Only a local smoke load run exists; no performance benchmarks have been taken.
- No simulator, Kafka integration or UI.

## Operational

- `/actuator/health` shows only the overall status; component status is not exposed.
- The application relies on its own `SET LOCAL lock_timeout` to bound lock waits; the database
  role has no default `lock_timeout` or `statement_timeout`, so a code path that forgot to set
  one could wait indefinitely.
- The Compose environment is for local development only: credentials come from a local `.env`
  file with development values, there is no TLS, and PostgreSQL is tuned with image defaults.
- The role initialisation script runs only when the PostgreSQL data volume is first created.
  Changing role definitions requires `docker compose ... down -v`, which deletes local data.

## Build and tooling

- The compiler runs with `-Xlint:all` but warnings are not yet treated as errors.
- Integration tests require a reachable Docker daemon.
- Gradle may download a Java 21 toolchain on first build if none is installed locally.

## Scope

See the non-goals in [PRODUCT_REQUIREMENTS.md](PRODUCT_REQUIREMENTS.md): no real bank or card
network connectivity, no compliance claims, and only a subset of camt.053 is supported.
