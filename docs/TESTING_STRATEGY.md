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
| `integrationTest` | `src/integrationTest` | Tests needing Docker: Spring context against PostgreSQL, and the event tests against Kafka and the Schema Registry. |
| `kafkaTest` | `src/integrationTest`, tag `kafka` | Only the event tests (outbox relay, consumers, projection, schema compatibility). They also run in `integrationTest`. |
| `check` | all | Formatting check, `test`, then `integrationTest`. |
| `concurrencyStudy` | `src/integrationTest`, tag `study` | Multi-threaded posting workloads A, B and C (several minutes); excluded from `integrationTest` and `check`. |
| `:processor-simulator:test` | `processor-simulator/src/test` | The simulator's own tests: idempotent replay, fault modes, inquiry. Part of `check`. |
| `chaosTest` | `src/chaosTest`, tag `chaos` | Fault injection against the Compose topology built from the release images, the correctness oracle and its self-test, and the backup and point-in-time restore drill. Not part of `check`; required before publishing. See "Fault injection and recovery". |
| `chaosDemo` | `src/chaosTest` | The narrated failure demo ([DEMO.md](DEMO.md)). |

Payment integration tests start two processor simulator instances in the test JVM, each on random
ports, and reset their faults and counters before every test. The simulator is a test dependency
only; no production class depends on it (an ArchUnit rule).

The integration suite is a separate source set so that slower Docker-heavy suites can run
independently of fast unit tests. Event tests are tagged `kafka` and can be run alone with
`./gradlew :ledger-service:kafkaTest`; they remain part of `integrationTest` and `check`.

Event tests share one Kafka broker (`apache/kafka:4.2.2`, KRaft, heap 256-512 MB, container memory
limit 1 GiB) and one Schema Registry (`confluentinc/cp-schema-registry:8.2.5`, heap 128-256 MB,
memory limit 640 MiB) on a Docker network, started once per test JVM by `EventInfrastructure`,
which registers the current schemas. Spring contexts for event tests use their own database
(`ledgerline_events`) in the shared PostgreSQL container, so the relay and consumers never see
rows written by other suites, and enable the relay and consumers only there.

No test can hang the build. Every JUnit Jupiter test and lifecycle method has a default timeout
(`junit.jupiter.execution.timeout.default`, 5 minutes, or 30 minutes for the `study` tag;
override with `-PtestMethodTimeout=...` or `-PstudyMethodTimeout=...`), and the Gradle test
tasks (`test`, `integrationTest`, `concurrencyStudy`) stop after 45 minutes (override with
`-PtestTaskTimeoutMinutes=...`), which also covers jqwik properties, which run on their own
engine. Application connections carry a 5 s `lock_timeout` and a 30 s `statement_timeout`;
owner-role connections opened by tests carry a 10 s `lock_timeout` (system property
`ledgerline.test.owner-lock-timeout`); and HTTP clients in tests have connect and read timeouts.
Both limits are proven by tests that block on purpose: `TestConnectionTimeoutsIT` holds a row lock
and shows a second owner connection fail with SQLSTATE 55P03 after the timeout, and
`./gradlew :ledger-service:taskTimeoutProbe -PtestTaskTimeoutMinutes=1` runs a test that sleeps
for two hours (`TaskTimeoutProbe`, tagged `timeout-probe` and excluded from `test`) and fails
with "Timeout has been exceeded" after one minute.

## Layers

| Layer | Purpose | Tools | Status |
|---|---|---|---|
| Unit | Pure domain logic: money arithmetic, state machines, matching rules. | JUnit Jupiter, AssertJ | Money, parsing, balance formulas, FX arithmetic and rate parsing, posting rules, token format and hashing, request fingerprints, invariant checks, idempotency key format; payment transition table (compared with the database's), fees, payment rules, outcome classification |
| Property | Invariants over generated inputs: balanced transactions, hold sequences, FX residuals, reconciliation determinism. | jqwik | Balance math against a naive model (in memory); posting sequences against the real database; Java and database no-negative decisions agree; FX results against a fraction reference and against the database check; random payment operation sequences with injected processor outcomes against a naive model of statuses and ledger effects; interleavings of operations, refunds, inquiries and duplicated, reordered or contradicting callbacks against a naive model |
| Integration with real dependencies | Schema, roles and privileges, migrations, repository SQL, API behaviour, triggers and constraints. | Testcontainers (PostgreSQL, later Kafka), Spring Boot test, real HTTP with `RestClient` | Ledger schema, triggers, privileges, services; every `/v1` endpoint, validation and error codes; authentication, scopes and ledger restriction; idempotency; retry; verifier; OpenAPI drift; payment flows against simulated processors, every simulator fault mode, uncertain-outcome resolution, crash recovery, routing, balance rebuild |
| Contract | The processor adapter's mapping of every HTTP response class, timeout and connection failure to an outcome class; webhook bodies against their published JSON Schemas. | WireMock; networknt json-schema-validator | `HttpProcessorClientContractTest`; `WebhookPayloadsTest`, `WebhookContract` in the webhook ITs |
| Architecture | Module boundaries and dependency rules. | ArchUnit | Ledger layering, money purity, no cycles; `api`, `security` and `verification` boundaries; payments layering, adapter isolation and no dependency of the ledger on payments; integration-test conventions |
| Concurrency | Contention on hot accounts, duplicate idempotent submissions, racing captures, racing period close. | JUnit with executors and latches against real PostgreSQL | Smoke tests; 50 concurrent identical idempotent requests; verification during concurrent postings; concurrency study (32 threads x 500 postings, high and low contention, overdraft race); FX conversions racing spends and opposite-direction conversions; forced deadlock and lock-timeout retries; capture racing cancel on one payment; concurrent creates with one key; wallet payments racing spends; resolver racing a client retry |
| Failure injection | Connection drops, latency, process kills between commit and publish, duplicate and reordered delivery. | Processor simulator fault modes; Toxiproxy; `docker kill` | In-JVM: processor errors before and after processing, timeouts after processing, dropped connections, refused connections, malformed answers; a test-only hook that aborts a request between the processor call and recording its outcome. Against the running topology (`chaosTest`): PostgreSQL resets, latency and SIGKILL; application SIGKILL at seven points; processor outage, latency, reset and black-holed responses; Kafka restart, crash and partition; Schema Registry outage; slow and black-holed webhook receiver; relay leader failover; point-in-time restore |
| Load and performance | Posting throughput and latency under contention; validation of the locking strategy. | k6 | Smoke scenario `load/k6/posting-smoke.js` (constant arrival rate, unique keys plus replays); no benchmarks yet |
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
the runtime role's exact table privileges, column-level update grants and executable functions,
and that it cannot alter history or reference data. `LedgerLifecycleDatabaseIT` does the same for
transaction kinds, reversals, holds and accounting periods, and `FxDatabaseIT` for FX conversion
records, legs, arithmetic, rounding and account system roles. `DatabaseBackstopIT` raises real
violations as the runtime role and checks their translation, counter and log line.

## Upgrade-path tests

Test containers start empty, so the suites above never run a migration against existing rows.
Upgrade-path tests close that gap, and every change that adds migrations is covered by them.

- **Fixtures.** `ledger-service/src/integrationTest/resources/upgrade/V<n>.sql` is a `pg_dump`
  of a database at migration `V<n>`, populated through the public API by representative flows:
  postings, a reversal and an adjustment, captured, released and open holds, a closed period, an
  FX conversion, card payments (captured, partially captured, refunded in part and in full,
  canceled, declined, left authorized), wallet payments (captured and refunded, canceled, left
  authorized) and the signed callbacks the simulator sent for them. The flows end with a clean
  verifier run before the dump is taken.
- **Recording a fixture.** Before a change adds migrations, run
  `./gradlew :ledger-service:generateUpgradeFixture` (the `UpgradeFixtureGenerator` test, tagged
  `upgrade-fixture` and excluded from the regular suites) and commit the new `V<n>.sql`. Earlier
  fixtures stay, so every recorded release keeps being upgraded.
- **The harness.** `UpgradePathIT` restores each fixture into its own database in the test
  container, checks that Flyway sees it at the recorded version, migrates it to the latest
  version, then starts the application against it and requires, for every ledger, a verifier run
  with no violations and a balance rebuild with no differences. It finally posts a new
  transaction into an upgraded ledger and verifies again. A temporary migration that corrupted
  one balance on upgrade made the harness fail with an `INV-03` violation.
- **Targeted backfill tests.** `AuthorizationExpiryUpgradeIT` migrates a database to the version
  before authorization expiry, records holds and card and wallet payments under that schema with
  raw SQL, then migrates to the latest version and checks the backfilled values. A migration that
  rewrites existing rows also gets a test of this kind for the values it writes.

## Property tests

- `BalanceModelProperties` (unit, 300 tries): random accounts on both normal sides and in
  several currencies, random balanced posted and pending transactions; domain balances must equal
  a naive reference computed by signed summation, and the trial balance must be zero.
- `PostingPropertiesIT` (integration, 100 tries, up to 15 operations each): random sequences of
  valid and deliberately invalid postings through `PostingService`. Results must match a reference
  model, including which postings are rejected for insufficient balance; rejected postings must
  leave the database unchanged; at the end balances, every historical version, drift and trial
  balance are checked.

- `NoNegativeDecisionPropertyIT` (integration, 1,000 tries): random valid starting balances on
  both normal sides and random posted or pending lines; `PostingRules.plan` must accept exactly
  when the database check constraint accepts the resulting balance row (written inside a
  savepoint that is rolled back).

- `LifecyclePropertiesIT` (integration, 60 tries, up to 25 operations each after funding three
  no-negative wallets): random fundings, spends, hold authorizations, captures, releases and
  reversals through the services. After every step the posted, pending and available balances
  must match a reference model of posted amounts plus open holds, including which operations are
  rejected and with which error; the verifier must report nothing at the end.

- `FxMathProperties` (unit, 2,000 tries): random amounts, rates and exponent pairs; the FX result
  must equal an independent reference built from integer fractions, with a residual of at most
  0.5.
- `FxDatabaseAgreementPropertyIT` (integration, 150 tries per property): the service accepts a
  conversion exactly when the Java computation does, with the same error otherwise, and stores
  Java's amounts; a raw-SQL conversion with Java's amounts commits while either neighbouring
  target is rejected by the database (`LL084` or `LL085`). An example checks that HALF_UP rounding
  of a tie is rejected.
- `PaymentModelProperties` (unit, 1,000 tries): random authorize, capture, cancel and resolution
  steps with injected processor outcomes; statuses and ledger effects must equal a naive model.
- `PaymentInterleavingProperties` (unit, 1,000 tries): random interleavings of card payment
  operations, refunds, inquiries and processor callbacks, where callbacks report any operation
  ever sent, in any order, any number of times and sometimes contradicting it. Statuses, ledger
  effects and the counts of no-op and conflicting callbacks must equal a naive model; a callback
  that is a no-op or a conflict must change nothing; a captured payment never leaves the captured
  states and the refunded total never decreases or exceeds the capture.

- `SettlementDateProperties` (unit, 2,000 tries per property): random instants, cutoffs, lags
  and holiday sets in six zones (including Asia/Kolkata and Australia/Lord_Howe); the settlement
  date must equal a naive day-walking reference that resolves cutoffs from the zone's offsets, and
  an item must settle on or before a date exactly when it is recorded before that date's
  `settledBefore` instant.
- `SettlementLinesTest` (unit, 1,000 tries in its property): settlement lines balance for every
  sign of gross and net, with zero lines omitted.
- `PayoutDateProperties` (unit, 2,000, 1,000, 2,000 and 2,000 tries): random calendars, holiday
  sets, schedules, lags and holds; payout dates, the next payout date, wallet payable-on dates and
  expected arrival must equal a naive day-walking reference.

jqwik prints the seed of each run; a failing seed can be replayed with `@Property(seed = "...")`.

## API, security and idempotency tests

API tests start the application on a random port and call it over real HTTP with API keys issued
for the test. They cover every endpoint, the strict request rules (JSON numbers for amounts, excess
precision, unknown properties, too many entries, conflicting query parameters, oversized bodies),
the status and `code` of each domain error, and keyset pagination while postings continue.
Security tests cover missing, malformed, unknown and revoked keys, missing scopes, ledger
restriction (404 for every resource of another ledger), attribution, Actuator exposure, the
bootstrap runner, and that no token or secret reaches the log output even with security and web
logging at TRACE. Idempotency tests cover byte-identical replay, key reuse with a different body,
50 concurrent identical requests, per-key namespaces, retry after a rejection, and a key held by an
open transaction. `LedgerLifecycleApiIT` covers account creation, holds, reversals, adjustments and
periods over HTTP, including replays with the original `Location`, a key reused for a different
operation, scopes and ledger restriction. `OpenApiSpecIT` checks that every financially effective
operation documents a required `Idempotency-Key` header and that administrative writes do not. The test HTTP client has a 90 second read timeout so a hung request fails the
test instead of the build.

## Concurrency, retry and verifier tests

- Retry: `PostingRetryLockTimeoutIT` holds a balance row from another session until the first
  attempt fails with 55P03; `PostingRetryDeadlockIT` creates a real deadlock with a raw-SQL session
  that locks in descending order. Both assert the retry counter and exactly one resulting
  transaction.
- Verifier: passes on consistent ledgers; reports a tampered balance row (INV-03), an unbalanced
  transaction written with the triggers disabled (INV-01) and a cross-ledger idempotency key
  (INV-05); runs repeatedly during concurrent postings without false violations; and runs on its
  schedule.
- Verifier tampering for holds, reversals and periods: a hold whose state disagrees with its
  authorization, a capture transaction that no longer matches the captured amount, a reversal
  that no longer mirrors its target, a posting created after its period closed, and a changed
  closing balance are each reported (`VerificationLifecycleIT`).
- Lifecycle races (`LedgerLifecycleConcurrencyIT`): capture, release and expiry racing on one
  hold; concurrent captures of one hold; a period close racing eight posting threads and an
  uncommitted raw-SQL posting; holds racing spends on a no-negative wallet; concurrent reversals
  of one transaction. Losers must fail with one specific domain error; any other failure,
  including a deadlock, fails the test.
- Timeouts (`DatabaseTimeoutsIT`): the connection defaults are visible through `SHOW`, Flyway's
  connections keep the server defaults, the verifier raises its statement timeout only inside
  its own transaction, and a lock wait without a local timeout fails with 55P03 after about 5 s.
- Payment races (`PaymentConcurrencyIT`): a capture and a cancel racing on one payment (one wins,
  the other gets 409); concurrent creates with one idempotency key (one payment, one processor
  authorization); wallet payments racing spends on a no-negative wallet (never negative); the
  resolver racing a same-key client retry on an unknown payment (one outcome). The verifier is
  clean after each.
- Uncertain outcomes (`PaymentFailureModesIT`, `PaymentRecoveryIT`, `PaymentRoutingIT`): a timeout
  after processing becomes unknown and is resolved by inquiry with exactly one processor
  authorization and one capture posting; an interruption between the processor call and recording
  its outcome is recovered with exactly one ledger effect; with one processor's circuit open, new
  payments go to the other, while an unknown payment is never sent to it (its key never reaches
  the second simulator).
- Payment database rules (`PaymentDatabaseIT`, owner role, raw SQL) and verifier tampering
  (`PaymentVerificationIT`, triggers disabled for the one statement): illegal transitions,
  processor reassignment, capture lines, unrecorded payment transactions, fee and hold mismatches.
- Balance rebuild (`BalanceRebuildIT`): a tampered balance row is reported by `VERIFY` without
  change, rewritten by `REPAIR`, and the verifier is clean afterwards.
- Concurrency study: see [ADR-0005](adr/0005-ordered-pessimistic-locking.md) for parameters and
  results.

## Event tests

- **Schema compatibility.** `SchemaHistoryTest` (unit) requires each schema in `src/main/avro` to
  equal the last recorded version in `src/main/avro-history` unless a new version is recorded
  (`-PupdateSchemaHistory=true`). `SchemaRegistryCompatibilityIT` registers the current schemas
  against a real registry with FULL_TRANSITIVE compatibility. It shows that a new field without a
  default, a removed field without a default, a changed field type, and a schema compatible only
  with the latest version are rejected before anything is registered; that adding or removing a
  field with a default is accepted; and that a reader on the older schema reads events written with
  the newer one. `SchemaHistoryTest` checks the same rule offline: the current schema reads every
  recorded version and every recorded version reads the current schema.
- **Round trips.** Every event maps to Avro JSON and Avro binary and back without loss, with money
  as `long` minor units and decimals as strings (`EventRoundTripTest`).
- **Completeness.** Owner-role raw-SQL tests show that a posted transaction, payment timeline
  row, FX conversion or period close without its outbox row fails at commit, that an outbox row
  without its fact fails, and that published rows cannot be changed or deleted
  (`OutboxDatabaseIT`). The jqwik property `OutboxPropertiesIT` runs random interleavings of
  postings, reversals and wallet payment operations (create, capture, cancel, refund, including
  rejected ones) and then requires exactly one event per posted transaction and timeline row, no
  event without its fact, and per-payment versions 1..n in timeline and insertion order.
- **Publication.** Every flow produces the expected events on the expected topics with the
  aggregate id as key, per-payment events in timeline order on one partition, and balanced
  `LedgerTransactionPosted` entries (`EventPublicationIT`).
- **Failure injection.** Broker paused during a workload (API keeps working, backlog drains);
  crash between acknowledgement and mark (every event published twice, consumers skip the
  copies); a row with a lower sequence committing after a later row was published (still
  published); two relays (only the leader publishes, the standby takes over without reordering
  when the leader stops or its backend is terminated); registry paused (relay pauses, then
  drains); consumer crash between commit and offset commit (redelivery skipped); a handler defect
  and a poison record (dead-letter topic, replay applies once); a rebalance mid-stream (every
  event applied once).
- **Projection.** Rebuild from the earliest offset equals the live projection and the payment
  tables, and a concurrent reader always sees one complete version.

## Webhook tests

- **Unit and property.** Signature construction and verification with one and two secrets and a
  timestamp tolerance; AES-GCM round trips, tampering, wrong associated data and old key ids; the
  retry schedule; every blocked address range and URL rule; payload mapping for every event type;
  the HTTP sender against a local server (redirects not followed, response read capped, timeouts,
  refused connections, an address that changes between registration and send, literals and mixed
  answers); and a jqwik property driving random sequences of delivery outcomes against a model of
  the state machine (no illegal transition, terminal states final).
- **Contract.** Every rendered body validates against its JSON Schema in `docs/api/webhooks/`
  (networknt json-schema-validator, draft 2020-12) and contains no processor keys, internal account
  ids or API key ids. `DocumentedVerifierTest` compiles the Java verifier from
  `docs/api/WEBHOOKS.md` and checks it against Ledgerline's signer.
- **API.** `WebhookApiIT`: creation with the secret shown once and stored only encrypted,
  idempotent replays without the secret, key reuse, validation and SSRF rejections, scopes and
  ledger-scoped 404s, rotation, test pings, redelivery and the delivery list.
- **End to end with Kafka.** `WebhookDeliveryIT` sends to an in-test receiver that verifies
  signatures: payment and refund events reach only subscribed endpoints, with stored bytes equal to
  received bytes; a receiver failing with 500 and 503, a slow receiver, a stopped and restarted
  receiver, 410, repeated failures leading to auto-disable; a worker stopping after the request
  (one repeated send after the lease expires, same event id and body, no corrupted state); a Kafka
  outage during payments; several dispatchers on one backlog (each event received once); a secret
  rotation during dispatch (every request verifies with the old or new secret). Every test asserts
  that no request was made while a transaction was open. `WebhookReplayIT` replays the payments
  topic from the earliest offset under a new consumer group, once with a new inbox name (only the
  unique key protects) and once with the live one, and finds no new delivery.
- **Database.** `WebhookSchemaEnforcementIT` checks every webhook trigger and constraint as the
  owner role with raw SQL; `LedgerPrivilegesIT` lists the runtime role's table, column and function
  privileges; `WebhookSecretLoggingIT` captures the log at TRACE (application, web, JDBC, HTTP
  client) during creation, rotation and a signed send and finds neither secret nor encryption key.

## Settlement tests

- **Unit.** `SettlementDatesTest` (worked examples on a New York calendar: before and at the cutoff,
  Friday after the cutoff, weekend, holiday Monday, year end, local date versus UTC, a cutoff in
  the spring-forward gap and in the fall-back overlap, `settledBefore`, terms validation, a calendar
  without business days); `ProcessorFeeScheduleTest` (HALF_EVEN ties, the cap, refund policies,
  validation); the simulator's `SettlementReportGeneratorTest` (same seed gives identical files,
  trailer totals equal the rows, every planted discrepancy is labelled, no discrepancies at rate
  zero, rates validated).
- **Jobs.** `SettlementJobIT` runs real card payments through the simulator and the job with a
  chunk size of 2: a mixed batch (fees, entries, balances, one event, verifier clean, and the
  simulator's zero-rate report equal to Ledgerline's items); a completed batch launched again is a
  no-op and a later refund settles late in the next batch; restart after a failure mid-chunk and
  after a failure before the close commits; a second launch while a job runs; two closes of one
  batch run concurrently without the job's advisory lock; integrations, ledgers and currencies kept
  apart, and an empty batch posting nothing; the API's cutoff guard, scopes and errors; the overdue
  review item (clock moved ten days ahead).
- **Database.** `SettlementDatabaseIT` checks every settlement trigger and constraint as the owner
  role with raw SQL (item immutability and eligibility, the unique source, batch lifecycle, totals,
  a forged settlement transaction, outbox completeness, reference-data guards, the runtime role's
  missing update grant on items) and that a settlement cannot be reversed. `LedgerPrivilegesIT`
  asserts the runtime role's exact privileges in the `batch` schema.
- **Verifier.** `SettlementVerificationIT` tampers with one fact per check (triggers disabled for
  the test) and expects exactly that check to report it.
- **Events.** `EventPublicationIT` closes a settlement batch, launches its job again and finds one
  `SettlementBatchClosed` on `ledgerline.settlement`.

## Payout tests

- **Unit.** `PayoutEligibilityTest` (card items only from a closed batch, wallet items after the
  hold), `PayoutFileFormatTest` (derived file id, header, ordered detail lines, trailer and checksum,
  content independent of input order, totals beyond the long range refused), `PayoutLinesTest` (payout and reversal lines), payout webhook rendering in
  `WebhookPayloadsTest`; the simulator's `PayoutBankTest` (zero rate pays every payout with its
  amount, same seed gives identical files, every planted outcome labelled, malformed files and
  account numbers refused, rates validated).
- **Jobs.** `PayoutJobIT` runs real card and wallet payments, settlement and the payout jobs: card
  items payable only after their batch closes and wallet items only after the hold; the file job
  submits the date's payouts, the file renders identically every time and the simulator's bank
  answers it with every payout paid; a return releases items that the next assembly pays exactly
  once; cancel before and after submission; minimum, non-positive and unfunded sums carry
  forward; disabled and weekly merchants; restart after a failure mid-assembly and before or after
  the file; a second launch while a job runs; future dates refused.
- **Concurrency.** `PayoutConcurrencyIT`: eight concurrent assemblies of one date create one
  payout; cancels racing the file job end with each payout either canceled and absent from any
  file or submitted and not canceled.
- **Database.** `PayoutDatabaseIT` checks every payout trigger and constraint as the owner role
  with raw SQL (one active item per source, item eligibility and immutability, the lifecycle,
  totals, a forged payout transaction, funding, file totals and immutability, outbox completeness,
  destination formats) and the runtime role's missing update, delete and view-write privileges.
- **Verifier.** `PayoutVerificationIT` tampers with one fact per check and expects exactly that
  check to report it, and covers both payout review items.
- **Events.** `PayoutEventsIT` moves payouts through created, submitted, returned and paid, finds
  one event per transition in order on `ledgerline.payouts`, and validates every payout webhook
  against its JSON Schema without the destination token.
- **Boundaries.** `TableOwnershipTest` assigns every table to a module and rejects SQL in one
  module that names another module's tables; its allowlist is empty, and a test fails on any
  entry that is no longer needed.

## Reconciliation tests

- **Unit.** `FileTextTest` (whole-file text rules), `BankStatementParserTest`,
  `SettlementReportParserTest` and `PayoutStatusParserTest` (headers, trailers, totals, checksums,
  spreadsheet formula prefixes refused), `SettlementMatchingTest` and `StatementReferencesTest`;
  the simulator's `BankStatementGeneratorTest` (same seed gives identical statements, every planted
  discrepancy labelled, a zero rate gives only matching lines, statements balance).
- **Properties.** `ReconciliationProperties` (jqwik): a generated statement balances (opening plus
  lines equals closing) and a wrong closing balance is `STATEMENT_UNBALANCED`; a report of exactly
  the expected items is fully matched; shifted items are `TIMING` and repeated ones `DUPLICATE`;
  quotes and carriage returns are refused as `NOT_TEXT`.
- **Flows.** `InboundFileIngestionIT` (duplicate bytes return the existing file, altered and
  truncated files are rejected whole, concurrent uploads of the same bytes register one file),
  `SettlementReportReconciliationIT` (matched, timing with automatic resolution, missing after the
  grace period, duplicate, amount and fee mismatches, unexpected rows), `PayoutStatusReconciliationIT`
  (status lines drive payout outcomes; amount mismatches and unknown payouts are breaks, never
  transitions), `BankStatementReconciliationIT` (matched deposits, payout debits and fees post bank
  cash; split, mismatched, duplicate and unexpected lines open breaks and post nothing; late
  deposits resolve their missing break; the cash check; write-offs), `InboundFilePollerIT`.
- **Restart.** `ReconciliationRestartIT` crashes the job while staging and after some postings and
  expects each line to be staged and posted once on retry.
- **Database and verifier.** `ReconciliationDatabaseIT` checks staging immutability, file sha
  uniqueness, the one-match indexes, forged bank transactions, event completeness, the write-off
  check and the runtime role's privileges as the owner role with raw SQL;
  `ReconciliationVerificationIT` tampers with one fact per check (INV-44 to INV-48) and covers the
  reconciliation review items.
- **Events.** `ReconciliationEventsIT` (real Kafka and Schema Registry) finds one
  `InboundFileIngested` per reconciled or rejected file, none for a resubmission, and one event per
  break transition in order with aggregate versions 1 and 2 on `ledgerline.reconciliation`.
- **Accuracy.** `ReconciliationAccuracyIT` generates simulator settlement reports, bank payout
  status files and bank statements with planted discrepancies for seeds 11, 23 and 47, reconciles
  them through the API, maps the resulting classes and breaks to the simulator's label vocabulary
  and requires every subject to be classified exactly as labelled. It writes the confusion matrices
  to `build/reports/reconciliation-accuracy.md`.

## Fault injection and recovery

`./gradlew --max-workers=1 :ledger-service:chaosTest` builds the `ledger-service` and
`processor-simulator` images, starts the Compose topology (`docker/compose.yaml` plus
`docker/chaos/compose.chaos.yaml`) and runs every scenario against it (ADR-0043). One scenario
class can be run alone with `--tests '*ApplicationCrashTest*'`, one scenario with
`--tests '*ApplicationCrashTest.killSettlementJobMidChunk'`. The task fails at once, with the
reason, when Docker has less than 6 GiB of memory or 4 CPUs; it is never skipped. Its containers
are limited to about 4 GiB of memory in total (4.8 GiB while the second application instance
runs); about 1.3 GiB was in use in a local run. The full set took 34 and 40 minutes in two local
runs.

Every path from the application to a dependency goes through a Toxiproxy proxy, so a scenario can
add latency, narrow the bandwidth, fragment responses, reset connections, black-hole responses or
cut the path. Processor callbacks travel from the simulators to the application directly, so a
scenario that must keep a processor request in flight also delays the simulator's callbacks
through its admin API. Process faults are real:
`docker kill --signal=KILL`, graceful stops and restarts with the same volumes. Secrets for a run
are generated in memory and never written to disk.

A seeded workload driver (`workload/Workload`) issues postings, card payments with automatic and
manual capture, wallet payments, partial refunds, FX conversions and holds with capture and
release, each with a fixed idempotency key, and retries an operation until its answer is definite.
The mix of operation kinds is configurable (`Workload.Mix`), and the driver runs a fixed number
of operations, runs until a condition holds, or starts operations at a fixed rate for a duration
on a bounded number of threads. It also drives a settlement, payout and reconciliation cycle from
the simulators' files.

| Scenario | Fault |
|---|---|
| 1 | PostgreSQL connections reset (`reset_peer`) during postings and payments |
| 2 | PostgreSQL latency of 6 s, beyond the 5 s lock timeout |
| 3 | PostgreSQL SIGKILL under load, restarted on the same volume |
| 4a-4g | Application SIGKILL during postings; between the processor call and recording its outcome; mid-chunk in a settlement job; mid-file in a reconciliation job; after a webhook was answered but before the result was recorded; while the outbox relay publishes a backlog; during approval execution |
| 5a-5e | Processor unreachable; slower than the client timeout; connection reset after processing; responses black-holed while requests arrive; a slow link that delivers responses at 1 KB/s in small, delayed fragments |
| 6a-6d | Kafka graceful restart; Kafka SIGKILL; partition between application and broker; Schema Registry unreachable |
| 7a-7b | Webhook receiver black-holed; slow receiver |
| 8 | Two application instances; the relay leader is killed |
| Drill | Base backup plus WAL archive; restore to an instant T, and restore after losing the primary |

After each scenario the correctness oracle (`oracle/CorrectnessOracle`) waits, within a bound, until
nothing is in flight (payments, refunds, processor attempts, outbox backlog, consumer lag, open
webhook deliveries, running batch jobs) and then checks:

- the verifier reports no violations on every ledger, the balance rebuild reports no drift, and
  the trial balance is zero per currency;
- no duplicate ledger effect: one payment, transaction, refund, conversion or hold per accepted
  client operation, and one capture or refund posting per processor operation;
- the processors agree with the ledger: the operations each simulator settled are exactly the ones
  Ledgerline confirmed, per-payment amounts agree, failed payments hold no live authorization, and
  fenced keys were never applied;
- every published outbox event is in Kafka (duplicates in the topic are allowed), nothing was
  dead-lettered, and each consumer applied each event once;
- the projection health check is clean;
- every succeeded webhook delivery was received at least once, the receiver saw nothing the
  database does not know, and no endpoint has two deliveries of one event;
- no batch job execution is left running.

It writes a JSON and a text report per scenario to `ledger-service/build/chaos-reports`, with the
recovery observations (time to healthy after a restart, outbox backlog, retries, quiescence time).
Scenario code asserts only that its fault reached the intended point; recovery is judged by the
oracle alone. `OracleSelfTest` corrupts a quiesced database through the superuser (balance drift,
an altered entry, a duplicated payment, a captured amount the processor disagrees with, an outbox
event missing from Kafka, a consumed outbox row deleted, a delivery the receiver never saw, a job
left running) and requires each corresponding check to fail. Any oracle failure is treated as a
defect: its root cause is fixed and covered by a test in the regular suites.

## Mutation checks

Tests that guard an invariant are checked by deliberately breaking the guarded mechanism and
confirming the tests fail, for example removing the deferred balance trigger or the `ORDER BY` in
the lock query, skipping the idempotency fingerprint comparison, claiming the idempotency key
outside the posting transaction, running the verifier at Read Committed, removing the period
locks, dropping the reversal unique index, skipping the hold row lock in capture, or allowing a
capture above the authorized amount in Java, rounding HALF_UP or dropping the exponent adjustment in
the Java FX computation, or removing the HALF_EVEN branch from the database FX check, classifying a read timeout as a
definite failure, sending inquiries and resends of an unknown payment to another processor,
posting the capture in the transaction that starts the request, or using a random processor key
per request, selecting outbox rows by a last-published-seq watermark, acknowledging a consumed
record before its database commit, removing the consumer inbox insert, letting every relay
publish, or writing outbox rows after the domain commit, sending webhooks inside the claiming
transaction, dropping the unique delivery key, following redirects, skipping the send-time address
check, or marking a delivery succeeded before sending it, sending a webhook again after its attempt cap,
dropping the unique settlement source, ignoring holidays in settlement dates, posting the
settlement in the item-writing step, or closing a batch without locking its row, dropping the unique deposit match on statement lines, posting bank cash for an unmatched deposit, skipping trailer validation, keeping a shifted item pending so it becomes missing instead of timing, applying a payout transition from an amount-mismatched status line, or opening a second missing break for a line already in a break. Mutations are applied temporarily and
never committed.

## OpenAPI drift

`OpenApiSpecIT` fetches `/v3/api-docs.yaml` from the running application and requires it to equal
the committed `docs/api/openapi.yaml`.

## Documentation claims: phrases the project does not claim

`DocumentationClaimsTest` (unit tests) scans `README.md` and every Markdown file under `docs/`. It
fails when a forbidden phrase appears outside a section whose heading says what the project does
not claim ("does not claim" or "do not claim"; subsections inherit it). Text is matched
case-insensitively across line breaks, and headings inside fenced code blocks are ignored. The
phrases are: "exactly-once delivery", "end-to-end exactly-once", "compliant with", "complies
with", "fully compliant", "FDIC requires" and "FDIC rule requires", "Nacha-conformant" and
"Nacha-compliant", "production-ready" and "used in production". The test also requires the
README and KNOWN_LIMITATIONS to contain such a section, and checks the scanner itself on sample
text. The list is kept short on purpose: adding a phrase is a documentation change reviewed like
any other.

## What the foundation tests prove today

- The database server is PostgreSQL 18 and matches the pinned image.
- Flyway applied the baseline migration successfully, as `ledgerline_owner`.
- The application datasource connects as `ledgerline_app`, which is not a superuser.
- `ledgerline_app` has `SELECT` and `INSERT` on owner-created tables, and is denied `CREATE`,
  `ALTER`, `DROP`, `TRUNCATE`, `UPDATE` and `DELETE` (SQLSTATE 42501).
- The application starts against the database; the `db` health contributor is `UP`, while
  `/actuator/health` shows anonymous callers only the overall status; `/actuator/info` (any valid
  key) exposes build information; `/actuator/prometheus` requires `ledger:admin`; no other
  Actuator endpoints are exposed.
- Startup fails with a clear error when the runtime password is wrong or when the application is
  configured to connect as a superuser.
- The Compose file and the integration tests use the same PostgreSQL image tag.
