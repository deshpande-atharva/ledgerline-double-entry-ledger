# Ledgerline

Ledgerline is a double-entry ledger, settlement and reconciliation service for a payments
platform that does card acquiring and runs a stored-value wallet with holds.

## The problem

Payment systems that keep balances as mutable numbers drift. A retried request is applied twice,
a partial failure leaves one side of a transfer written and the other not, and external events
(captures, refunds, payouts) arrive late or out of order. At settlement time the platform's view
of money no longer matches the processor's payout report or the bank statement, and nobody can
explain the difference.

Ledgerline is designed to address this by:

- deriving every balance from an immutable, append-only double-entry journal;
- making every mutating operation idempotent;
- running end-of-day settlement with explicit cutoffs;
- ingesting processor settlement reports, bank payout status files and bank statements, and
  reconciling them against the ledger deterministically, with every difference recorded as a
  classified, auditable break.

See [docs/PRODUCT_REQUIREMENTS.md](docs/PRODUCT_REQUIREMENTS.md) for the full scope and
[docs/SYSTEM_ARCHITECTURE.md](docs/SYSTEM_ARCHITECTURE.md) for the design.

## Direction: proof over asserted state

The direction of Ledgerline is to prove where money is instead of asserting it. At an explicit
daily cutoff, the goal is to show that the balances of the beneficial owners of pooled funds,
plus reconciling items that are named, owned and aging, equal the control balances reported by
the bank and the processor; that every other difference is a typed break; and that an
independent party can rebuild every owner's balance from a standardized export and its control
totals ([ADR-0046](docs/adr/0046-proof-over-asserted-state.md)).

This is a direction, not a description of what exists. The proof itself is planned, not built:

- **Built and tested:** the double-entry ledger with database-enforced invariants, the invariant
  verifier and balance rebuild, settlement, payouts, file ingestion and reconciliation with a break
  register, maker-checker approvals, fault injection with a correctness oracle, and a
  point-in-time restore drill (see Status below).
- **Built, supporting the direction:** payment orchestration (payment intents over simulated
  processors, uncertain outcomes, refunds, callbacks, expiry), events and webhooks. They produce
  the money movements a proof has to account for; they are not the proof.
- **Planned:** a cutoff model with typed, owned, aging reconciling items; feed continuity and
  count and gross controls; beneficial owners with titling evidence; a daily ownership proof; a
  standardized export; an independent verifier; bitemporal as-of queries (see the
  [roadmap](#roadmap) and [docs/PRODUCT_REQUIREMENTS.md](docs/PRODUCT_REQUIREMENTS.md#planned-requirements)).

## Status

The ledger core and its posting API are implemented and tested. Implemented:

- money and currency types with integer minor units and exponent-aware parsing;
- holds: authorize, capture once (as a separate transaction at capture time), release, and
  scheduled expiry, with the lifecycle enforced in the database;
- reversals (at most once, never of a reversal) and adjustments with a mandatory reason, as new
  linked transactions;
- accounting periods: half-open UTC periods that never overlap, a race-free close that records
  closing balances, and no posting into a closed period;
- FX conversion at a caller-supplied rate through FX position accounts, rounded HALF_EVEN, with
  the rate, unrounded result, rounding mode and residual recorded and re-checked by the database;
- ledgers, accounts, transactions, entries and materialized balances in PostgreSQL;
- database-enforced balancing, entry immutability, currency and ledger isolation, and a
  no-negative backstop, which hold even for raw SQL that bypasses the application;
- a posting engine with deterministic row locking, atomic balance updates and bounded retry of
  transient lock failures;
- a versioned REST API (`/v1`) with problem-details errors and an OpenAPI description;
- idempotent posting, reversal, hold and FX conversion operations: one effect per idempotency key,
  byte-identical replays with the original `Location`;
- scoped API keys, optionally restricted to one ledger, with every transaction, hold and period
  close attributed to the key that made it;
- connection-level lock, statement and idle-in-transaction timeouts;
- current and historical balance queries, trial balance, and an invariant verifier that checks a
  ledger on a consistent snapshot, on demand or on a schedule;
- Prometheus metrics for posting, locking, idempotency, retries and verification;
- a payments-platform chart of accounts;
- payment orchestration over simulated card processors and internal wallets: authorize, capture
  once (partial allowed) and cancel, with merchant fees posted at capture and ledger entries only
  for confirmed outcomes;
- handling of uncertain processor outcomes: requests that time out after sending are marked
  unknown and resolved only by asking the same processor or resending with the same key;
  interrupted requests are recovered; new payments avoid a processor whose circuit breaker is open;
- refunds of captured payments: several partial refunds, card refunds through the payment's
  processor and wallet refunds credited at once, never more in total than was captured, with a
  ledger entry only for a confirmed refund;
- signed processor callbacks, stored before they are acknowledged and applied as evidence of an
  outcome: duplicates have no effect, a late callback never moves a payment backwards, and a
  callback contradicting a recorded outcome is kept for review instead of applied;
- expiry of authorizations not captured in time: a card payment expires without a ledger effect,
  a wallet payment together with its hold, and a capture at or after the expiry is refused;
- a separate processor simulator application with configurable failure modes, used by the tests;
- balance rebuild from the journal: verify by default, repair only on request and only when a
  difference exists;
- domain events: every posted transaction, payment and refund transition, FX conversion and
  period close writes an event in the same database transaction (the database refuses a commit
  without it), and a single relay publishes the events to Kafka in order per aggregate, as Avro
  records checked against a Schema Registry. Delivery is at least once; consumers apply each event
  once by recording it in the same transaction as its effect, and records they cannot process go
  to a dead-letter topic from which they can be replayed. The ledger never reads balances from
  Kafka;
- a merchant activity read model built from payment events, eventually consistent, rebuildable
  from the topic without downtime, and checked against the payment tables;
- signed merchant webhooks for payment and refund events, delivered at least once with retries,
  signing secrets stored encrypted and rotatable, URLs restricted to public addresses checked again
  on every send, and a public payload contract ([docs/api/WEBHOOKS.md](docs/api/WEBHOOKS.md));
- settlement of card activity: a business calendar with cutoffs and holidays, processor fee
  schedules, and restartable batch jobs that place each capture and refund in exactly one
  settlement batch and post the batch at close to settlement clearing and processor fee expense;
  the simulator produces its own settlement reports with labelled discrepancies for future
  reconciliation;
- merchant payouts: payout settings with synthetic destination tokens, payable items that become
  eligible once their settlement batch is closed (card) or after a hold (wallet), restartable batch
  jobs that create at most one active payout per source transaction and write deterministic
  instruction files, bank returns and cancellations that release items for a later payout (both
  are recorded with the ledger's reversing entry `PAYOUT_REVERSAL`; a return is the bank sending a
  payout back, which is not an ACH reversal), payout
  events and webhooks ([docs/api/PAYOUTS.md](docs/api/PAYOUTS.md)); the simulator's bank answers
  instruction files with labelled outcomes;
- file ingestion and reconciliation: processor settlement reports, bank payout status files and
  bank statements (synthetic formats of this project, and a documented subset of ISO 20022
  camt.053.001.08 validated against this project's own subset schema, with no conformance claim)
  are registered once by content hash, validated whole and staged immutably; settlement
  reports are matched to settlement batch items, status files drive payout outcomes, and bank
  statement lines that match a settlement deposit, a paid payout or a bank fee rule post bank cash,
  while every other difference opens a break in a break register with resolutions and write-offs
  through adjustments ([docs/api/RECONCILIATION.md](docs/api/RECONCILIATION.md)). Classification
  is measured against the simulators' labelled discrepancies;
- matching when references degrade: lines are matched automatically only when line and subject
  choose each other uniquely, and every other plausible case waits in an ambiguity queue with its
  stored candidates; maker-checker approvals, executed by a second API key, for break
  write-offs, manual matches (one statement line may match several settlement batches or payouts
  that sum to it) and every manual adjustment except those that touch no protected account and
  stay within the ledger's threshold;
- hardened container images of the ledger service and the processor simulator, and a fault
  injection suite that runs the whole system in Docker behind Toxiproxy, kills, restarts, slows
  and partitions each dependency and the application, and checks recovery with one correctness
  oracle; the oracle's self-test corrupts a database and requires every check to fail;
- a backup and point-in-time restore drill (WAL archiving, `pg_basebackup`, restore into a fresh
  server verified by the application) and a disaster-recovery runbook in
  [docs/OPERATIONS.md](docs/OPERATIONS.md#disaster-recovery);
- a narrated failure demo that runs on Linux, macOS and Windows ([docs/DEMO.md](docs/DEMO.md)).
  Recovery times reported by these suites are observations from one local machine, not
  benchmarks.

Not built yet: the cutoff and ownership proof described under Direction; performance
engineering; rate feeds and FX revaluation; merchant-managed webhook endpoints (they are managed
with admin keys for now); human identities for approvals (approvers are API keys); BAI2 and NACHA
files; replicated PostgreSQL and Kafka; cloud deployment; and the UI. See [CHANGELOG.md](CHANGELOG.md) and
[docs/KNOWN_LIMITATIONS.md](docs/KNOWN_LIMITATIONS.md).

## Roadmap

In order; nothing below is built yet.

1. **Cutoff and reconciling-item proof** (FR-40 to FR-44): typed, owned, aging reconciling items;
   break taxonomy with owners; feed continuity and count and gross controls; bank, processor,
   ledger and projection views compared at a cutoff. Also: database connectivity failures answered
   as 503 with `Retry-After`; an audit record for every adjustment-threshold change; a job-level
   test for a duplicate settlement item; the fault-free fault-injection baseline reconciling with
   zero breaks, and the correctness oracle failing on any unexplained cash residual.
2. **Ownership proof** (FR-45 to FR-49): beneficial owners and custodial accounts with titling
   evidence, a daily ownership proof, a standardized export, an independent verifier with a
   recovery-from-export drill, and bitemporal as-of queries; the oracle checks the ownership proof.
3. **Performance**: outbox cost, lock strategies, latency percentiles and repeated runs;
   reconciliation accuracy at thousands of lines with a matching-window trade-off; proof
   computation cost at scale.
4. **Readiness audit** of every public claim against tests and measurements.
5. **ACH and funding** (FR-50): returns, reversals and reinitiation on banking-day clocks, ACH-debit
   funding, provisional and final balances, human approvers.
6. **Operations console**: break queue, proof view and lineage investigation.
7. **Observability**, then **cloud deployment** on Azure with Terraform and CI (including the
   documented TypeScript webhook verifier, which no test runs today). There is no CI and no cloud
   deployment today.
8. An optional read-only assistant over operational data, recommended to drop.
9. Final audit and engineering report.

## What Ledgerline does not claim

- **No regulatory compliance.** Ledgerline is an engineering project. It claims no compliance with
  any regulation or standard. The FDIC's custodial-account recordkeeping rule (89 FR 80135,
  proposed 12 CFR Part 375) is a proposal, not a final rule; the planned ownership proof is
  designed with the shape of that proposal in mind and does not implement any requirement.
- **"FBO" proves nothing on its own.** A "for the benefit of" account title indicates an agency
  relationship; it does not prove who owns the funds. Pooled or omnibus accounts describe
  commingling, not ownership.
- **No exactly-once delivery.** Events and webhooks are delivered at least once; consumers make
  business effects happen once by deduplicating in the same database transaction as the effect.
- **No Nacha conformance and no ISO 20022 conformance.** Payout files and status files are
  synthetic formats of this project; bank statements are synthetic or a documented camt.053
  subset validated against this project's own subset schema.
- **No production use.** Ledgerline has not processed real money. Recovery times, throughput and
  accuracy figures in this repository are observations from one local machine with synthetic data,
  not benchmarks.
- **No industry figures.** Ledgerline does not quote vendor accuracy figures, industry break rates
  or loss figures from industry incidents.

## Technology

| Area | Choice |
|---|---|
| Language / runtime | Java 21 (Gradle toolchain) |
| Framework | Spring Boot 4.1 |
| Persistence | PostgreSQL 18, Spring JDBC (`JdbcClient`), Flyway |
| API and security | Spring MVC, Spring Security (API keys), springdoc-openapi |
| Events | Apache Kafka 4.2 (KRaft), Spring Kafka, Apache Avro, Confluent Schema Registry |
| Batch jobs | Spring Batch (JDBC job repository on PostgreSQL) |
| Metrics | Micrometer with the Prometheus registry |
| Build | Gradle (Kotlin DSL, version catalog, wrapper) |
| Tests | JUnit Jupiter, AssertJ, jqwik, ArchUnit, Testcontainers (PostgreSQL, Kafka, Schema Registry) |
| Local environment | Docker Compose |

The reasons for these choices are recorded in [docs/adr](docs/adr).

## Prerequisites

- Docker with Docker Compose v2, running. Integration tests use Testcontainers and need a
  reachable Docker daemon.
- A JDK of version 17 or later to launch the Gradle wrapper. The Gradle daemon, compilation and
  tests all run on Java 21; if no Java 21 installation is found, Gradle downloads one.
- No global Gradle installation is needed; use the wrapper.

## Build and test

```sh
./gradlew check            # formatting check, unit tests and integration tests
./gradlew test             # unit tests only
./gradlew integrationTest  # integration tests only (needs Docker)
./gradlew :ledger-service:kafkaTest          # only the event tests (Kafka, Schema Registry)
./gradlew spotlessApply    # format sources
./gradlew :ledger-service:concurrencyStudy   # multi-threaded posting workloads (minutes)
./gradlew --max-workers=1 :ledger-service:chaosTest   # fault injection in Docker (needs 6 GiB, 4 CPUs)
./gradlew --max-workers=1 :ledger-service:chaosDemo   # narrated failure demo, see docs/DEMO.md
```

`chaosTest` is not part of `check`. It builds the images, starts the topology in
`docker/chaos/compose.chaos.yaml` under the Compose project `ledgerline-chaos`, and removes it with
its volumes afterwards. A single scenario runs with, for example,
`--tests '*ApplicationCrashTest.killRelayMidBatch'`.

The committed OpenAPI description, [docs/api/openapi.yaml](docs/api/openapi.yaml), is checked
against the running application by an integration test. After an intended API change, regenerate
it with `./gradlew :ledger-service:integrationTest --tests '*OpenApiSpecIT' -PupdateOpenApiSpec=true`
(that run fails once to flag the change) and commit the result.

Integration tests start a PostgreSQL container from the same pinned image and role
initialisation script as the Compose environment, so they never depend on a locally running
database.

## Run locally

```sh
cp .env.example .env       # local development values; .env is not committed
docker compose -f docker/compose.yaml --env-file .env up -d
./gradlew :ledger-service:registerSchemas  # once per new Schema Registry volume
./gradlew :ledger-service:bootRun --args='--spring.profiles.active=local'
curl http://localhost:8080/actuator/health
docker compose -f docker/compose.yaml --env-file .env down
```

Compose starts PostgreSQL, a single-node Kafka broker (KRaft) and a Schema Registry, all bound to
`127.0.0.1`. The application creates its topics on start and publishes through the relay; it does
not register schemas itself, so `registerSchemas` (against `http://localhost:8081`, or
`-PschemaRegistryUrl=...`) must run first. Until it has, postings still succeed and their events
wait in the outbox.

### API keys

Every API call except `/actuator/health` needs an API key. To create the first one, start the
application once with the bootstrap option:

```sh
./gradlew :ledger-service:bootRun \
  --args='--spring.profiles.active=local --ledgerline.bootstrap-api-key.enabled=true'
```

It creates a key with the scopes `ledger:read`, `ledger:post` and `ledger:admin` and prints the
token once to standard output, never to the log. Store it; it cannot be recovered, because only
its SHA-256 hash is kept. Each start with the option creates another key, so remove the option
afterwards. `ledgerline.bootstrap-api-key.name`, `.scopes` and `.ledger-id` customise the key.
Approvals need a second key with `ledger:approve` (for example
`--ledgerline.bootstrap-api-key.scopes=ledger:read,ledger:approve`); a key never approves its own
request.

### Example requests

```sh
TOKEN=ll_...   # the bootstrap token

curl -s -X POST http://localhost:8080/v1/ledgers \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"name":"demo","currency":"USD"}'
# the response lists the ledger id and its chart of accounts

curl -s -X POST http://localhost:8080/v1/ledgers/$LEDGER/transactions \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -H 'Idempotency-Key: order-1001' \
  -d '{"description":"card capture","entries":[
        {"accountId":"'$RECEIVABLE'","direction":"DEBIT","amount":{"amount":"12.34","currency":"USD"}},
        {"accountId":"'$PAYABLE'","direction":"CREDIT","amount":{"amount":"12.34","currency":"USD"}}]}'

curl -s http://localhost:8080/v1/accounts/$PAYABLE/balance -H "Authorization: Bearer $TOKEN"
curl -s -X POST http://localhost:8080/v1/ledgers/$LEDGER/verification-runs \
  -H "Authorization: Bearer $TOKEN"
```

Holds, reversals and periods follow the same pattern. `$CASH` and `$WALLET` are the
`BANK_CASH` and `CUSTOMER_WALLETS` accounts from the ledger response, `$HOLD` is the id returned by
the authorization and `$TRANSACTION` the id of the card capture posted above. Customer wallets may
not go negative, so the wallet is funded first:

```sh
curl -s -X POST http://localhost:8080/v1/ledgers/$LEDGER/transactions \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -H 'Idempotency-Key: topup-1001' \
  -d '{"description":"wallet top-up","entries":[
        {"accountId":"'$CASH'","direction":"DEBIT","amount":{"amount":"50.00","currency":"USD"}},
        {"accountId":"'$WALLET'","direction":"CREDIT","amount":{"amount":"50.00","currency":"USD"}}]}'
EXPIRES_AT=$(date -u -d '+1 hour' +%Y-%m-%dT%H:%M:%SZ)   # GNU date
curl -s -X POST http://localhost:8080/v1/ledgers/$LEDGER/holds \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -H 'Idempotency-Key: auth-2001' \
  -d '{"sourceAccountId":"'$WALLET'","destinationAccountId":"'$PAYABLE'",
       "amount":{"amount":"20.00","currency":"USD"},"expiresAt":"'$EXPIRES_AT'"}'
curl -s -X POST http://localhost:8080/v1/holds/$HOLD/capture \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -H 'Idempotency-Key: capture-2001' -d '{"amount":{"amount":"15.00","currency":"USD"}}'
curl -s -X POST http://localhost:8080/v1/transactions/$TRANSACTION/reversal \
  -H "Authorization: Bearer $TOKEN" -H 'Idempotency-Key: refund-3001'
curl -s http://localhost:8080/v1/ledgers/$LEDGER/periods -H "Authorization: Bearer $TOKEN"
```

A hold's `expiresAt` must be in the future and at most 30 days ahead (configurable).

An FX conversion needs an FX position account in each currency; the template creates the one for
the ledger's currency. `$EUR_WALLET` is the id returned by the first request; the rate is euros per
dollar:

```sh
curl -s -X POST http://localhost:8080/v1/ledgers/$LEDGER/accounts   -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json'   -d '{"code":"WALLET_EUR","name":"EUR wallet","type":"LIABILITY","normalBalance":"CREDIT",
       "currency":"EUR","allowNegative":false}'
curl -s -X POST http://localhost:8080/v1/ledgers/$LEDGER/accounts   -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json'   -d '{"code":"FX_POSITION_EUR","name":"FX position EUR","type":"ASSET","normalBalance":"DEBIT",
       "currency":"EUR","allowNegative":true,"systemRole":"FX_POSITION"}'
curl -s -X POST http://localhost:8080/v1/ledgers/$LEDGER/fx-conversions   -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json'   -H 'Idempotency-Key: fx-4001'   -d '{"sourceAccountId":"'$WALLET'","targetAccountId":"'$EUR_WALLET'",
       "sourceAmount":{"amount":"10.00","currency":"USD"},"rate":"1.0845",
       "rateSource":"treasury-desk","quoteReference":"q-4001"}'
curl -s http://localhost:8080/v1/ledgers/$LEDGER/fx-positions -H "Authorization: Bearer $TOKEN"
```

Payments run against a processor. Start the simulator in a second terminal
(`./gradlew :processor-simulator:bootRun`; API on port 8090, admin on 8091), register it once as a
processor integration (shared by all ledgers; a 409 means it is already registered), let the
ledger route to it, register a merchant, then pay by card or from the funded wallet. `$MERCHANT`
and `$PAYMENT` are ids returned by the merchant and wallet payment requests:

```sh
curl -s -X POST http://localhost:8080/v1/processor-integrations \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"code":"SIM-A","baseUrl":"http://localhost:8090","enabled":true}'
curl -s -X POST http://localhost:8080/v1/ledgers/$LEDGER/processors \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"integrationCode":"SIM-A","currency":"USD","priority":1,"enabled":true}'
curl -s -X POST http://localhost:8080/v1/ledgers/$LEDGER/merchants \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"code":"SHOP-1","name":"Demo shop","currency":"USD","feeBps":290,
       "feeFixed":{"amount":"0.30","currency":"USD"}}'
curl -s -X POST http://localhost:8080/v1/payments \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -H 'Idempotency-Key: pay-5001' \
  -d '{"merchantId":"'$MERCHANT'","amount":{"amount":"100.00","currency":"USD"},
       "method":"CARD","cardToken":"tok_visa_demo","captureMode":"AUTOMATIC"}'
curl -s -X POST http://localhost:8080/v1/payments \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -H 'Idempotency-Key: pay-5002' \
  -d '{"merchantId":"'$MERCHANT'","amount":{"amount":"20.00","currency":"USD"},
       "method":"WALLET","walletAccountId":"'$WALLET'","captureMode":"MANUAL"}'
curl -s -X POST http://localhost:8080/v1/payments/$PAYMENT/capture \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -H 'Idempotency-Key: capture-5002' -d '{"amount":{"amount":"12.00","currency":"USD"}}'
curl -s -X POST http://localhost:8080/v1/payments/$PAYMENT/refunds \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -H 'Idempotency-Key: refund-5002' \
  -d '{"amount":{"amount":"5.00","currency":"USD"},"reason":"item returned"}'
curl -s -X POST http://localhost:8080/v1/ledgers/$LEDGER/balance-rebuilds \
  -H "Authorization: Bearer $TOKEN"
```

Payment events feed the merchant activity read model; it lags the payment by the publication
and consumption delay, which the response reports as `lagEvents`:

```sh
curl -s http://localhost:8080/v1/merchants/$MERCHANT/activity -H "Authorization: Bearer $TOKEN"
```

Merchants receive the same changes as signed webhooks ([docs/api/WEBHOOKS.md](docs/api/WEBHOOKS.md)).
Signing secrets are stored encrypted, so set `LEDGERLINE_WEBHOOK_KEY` in `.env` first (for example
`openssl rand -base64 32`) and restart the application. The `local` profile allows plain `http` to
`localhost` and `127.0.0.1`; anywhere else an endpoint must be `https` on a public address. With a
receiver listening on port 9000, `$ENDPOINT` being the endpoint id from the first response and
`$DELIVERY` a delivery id from the list:

```sh
curl -s -X POST http://localhost:8080/v1/merchants/$MERCHANT/webhook-endpoints \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -H 'Idempotency-Key: endpoint-6001' \
  -d '{"url":"http://localhost:9000/hooks","enabledEvents":["payment.captured","refund.succeeded"]}'
# the response contains the signing secret (whsec_...) once
curl -s -X POST http://localhost:8080/v1/webhook-endpoints/$ENDPOINT/test \
  -H "Authorization: Bearer $TOKEN"
curl -s http://localhost:8080/v1/merchants/$MERCHANT/webhook-deliveries \
  -H "Authorization: Bearer $TOKEN"
curl -s http://localhost:8080/v1/webhook-deliveries/$DELIVERY -H "Authorization: Bearer $TOKEN"
```

Card tokens are simulated strings (`tok_...`); a token containing 12 or more consecutive digits is
rejected, so card numbers cannot be stored. A payment response
is `201` when the outcome is known and `202` while it is unknown or in flight; replaying a payment
request returns the payment's current state.

Amounts are decimal strings in major units; JSON numbers are rejected. Repeating the posting with
the same `Idempotency-Key` returns the original response with `Idempotent-Replayed: true` and posts
nothing. Errors are `application/problem+json` with a stable `code`. The full contract is in
[docs/api/openapi.yaml](docs/api/openapi.yaml).

The `local` profile reads `.env` from the repository root. If port 5432 is already used on your
machine, set `POSTGRES_HOST_PORT` in `.env` to a free port; both Compose and the application use
it. `KAFKA_HOST_PORT` (default 9092) and `SCHEMA_REGISTRY_HOST_PORT` (default 8081) work the same
way. PostgreSQL is bound to `127.0.0.1` only.

`docker compose ... down -v` also deletes the data volume; the role initialisation script runs
again on the next start.

### Load smoke test

`load/k6/posting-smoke.js` drives a constant arrival rate of postings with a share of replays.
It runs in the pinned k6 image (k6 v2.4.0), so nothing needs to be installed:

```sh
TOKEN=ll_... docker run --rm -i -e TOKEN -e BASE_URL=http://host.docker.internal:8080 \
  grafana/k6@sha256:3d8e5c7f1d53ec59408c2ffbd9943602a0985ffcbd4a2430ec00f3ffca89796e run - < load/k6/posting-smoke.js
```

It is a smoke test, not a benchmark.

## Database roles

| Role | Used by | Privileges |
|---|---|---|
| `postgres` | container bootstrap only | superuser; never used by the application |
| `ledgerline_owner` | Flyway migrations | owns database `ledgerline` and schema `ledger` |
| `ledgerline_app` | application runtime | `CONNECT`, `USAGE` on `ledger`, `SELECT` and `INSERT` on tables created by the owner; no DDL, no `UPDATE`/`DELETE` unless a migration grants it for a specific table |

Migrations grant each ledger table's privileges explicitly. Journal tables
(`ledger_transactions`, `entries`) are append-only for the runtime role. The only updates it may
make are column-level: the balance sums and version on `account_balances`, and the completion
columns of a claimed idempotency key. The application refuses to start if its datasource cannot
connect or is connected as a superuser.

## Repository layout

```
ledger-service/            Spring Boot service
  src/main/                application code, configuration, Flyway migrations
  src/test/                unit tests
  src/integrationTest/     integration tests (Testcontainers)
processor-simulator/       standalone simulated card processor (test dependency of the service)
docker/                    Compose file and PostgreSQL initialisation scripts
docs/                      requirements, invariants, architecture, research, ADRs
```

## License

Licensed under the [Apache License, Version 2.0](LICENSE). See [NOTICE](NOTICE).
