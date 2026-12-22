# Known Limitations

## Functional

- The ledger core has no HTTP API; it is usable only as a service inside the application.
- Holds, reversals, accounting periods and FX conversion are not implemented. The schema already
  has the status columns they need, but only `POSTED` transactions are written.
- Historical balance queries cover posted entries only.
- There is no idempotency for postings yet: retrying a call posts twice.
- No authentication or authorization. The only endpoints are Actuator `health` and `info`.
- The no-negative rule has been tested with a concurrency smoke test, not a full concurrency
  study, and no performance measurements have been taken.
- The deferred balance trigger re-checks the whole transaction once per inserted entry; its cost
  has not been measured.
- No simulator, Kafka integration or UI.

## Operational

- `/actuator/health` shows only the overall status; component status is not exposed.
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
