# Known Limitations

## Functional

- FX conversion uses a rate supplied by the caller with its source and quote reference. There is
  no rate feed, no quote expiry or spread, and no check that a rate is plausible beyond being
  positive, below 1e9 and at most 12 fractional digits.
- Open FX positions are not revalued and there is no FX profit and loss: position accounts hold
  the accumulated amounts in their own currencies only. Reversing a conversion mirrors it at the
  original amounts; it does not reconvert at a current rate.
- Conversions are within one ledger; FX position accounts other than the default currency's are
  opened through the accounts endpoint before converting.
- A server-side FX computation defect is answered with 500 (the `LL08x` database checks are not
  mapped to client errors) and counted by `ledger_database_backstop_rejections_total`.
- The verifier's "posted after close" check cannot see a posting whose transaction started before
  the close, because `created_at` is the transaction start time; the closing-balance check is the
  primary detector (ADR-0014).
- A hold is captured at most once. The uncaptured remainder is released by the capture; multiple
  partial captures per hold are a non-goal.
- Capture is rejected once a hold's expiry time has passed, even before the expiry job has run;
  release is still accepted until the job expires the hold.
- Forced reversals are out of scope: a reversal that would take a no-negative account below zero
  is rejected with `INSUFFICIENT_AVAILABLE_BALANCE`, like any other posting.
- Manual adjustments are posted directly by a key with `ledger:post`; maker-checker approval
  (FR-15) is not built yet.
- Accounting periods are UTC intervals. Ledger reporting time zones are out of scope; ledger
  creation opens the current and next UTC calendar month and further periods are opened through
  the API. A closed period cannot be reopened, and a period can close only after it ends.
- Opening and closing periods are not attributed to a principal beyond `closed_by_api_key_id`;
  account creation is not attributed.
- Historical balance queries cover posted entries only.
- Idempotency keys are retained indefinitely; there is no retention period or purge yet.
- A request rejected with 4xx does not consume its idempotency key, so a later request with the
  same key and a different body is processed instead of rejected as a reuse (by design; see
  ADR-0010).
- API keys have no expiry, rotation endpoint or rate limit; revocation is done in the database.
  Attribution covers transactions (including reversals, adjustments and FX conversions), holds, period close,
  idempotency keys and verification runs; breaks do not exist yet.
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
- Application connections start with `lock_timeout` 5s, `statement_timeout` 30s and
  `idle_in_transaction_session_timeout` 60s (ADR-0015). Connections opened outside the
  application datasource, such as Flyway's and operators' sessions, keep the server defaults.
- The hold expiry job runs on every application instance; concurrent runs skip each other's
  locked holds rather than coordinating. Its batch size and schedule are configuration, not
  measured.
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
