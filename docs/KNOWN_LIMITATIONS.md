# Known Limitations

## Functional

- No ledger functionality exists yet: no accounts, transactions, balances, holds, settlement,
  ingestion or reconciliation.
- No authentication or authorization. The only endpoints are Actuator `health` and `info`.
- No simulator, Kafka integration or UI.

## Operational

- `/actuator/health` shows component status (for example `db`) to anonymous callers, without
  details. This will be restricted once authentication exists.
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
