# Known Limitations

## Functional

- Processors are simulated; there is no integration with a real processor or card network. Card
  tokens are simulated strings (`tok_...`); a check constraint rejects anything that looks like a
  card number.
- Authorization expiry uses one configured card validity window for every processor (default 7
  days, counted from the first authorization request) and the configured wallet hold lifetime;
  there are no per-processor or per-card-scheme windows. Expired payments are found by a scheduled
  job, so a payment can stay `AUTHORIZED` past its expiry until the job runs; a capture in that
  interval is refused, a cancel is still accepted.
- Processor callback secrets are read from configuration or the environment; one active secret per
  processor (no rotation overlap), and no secret store yet. The callback inbox keeps every
  delivery without a retention policy. Conflicting callbacks and callbacks still unmatched after
  their retry window are kept for review; there is no review workflow yet.
- Callbacks needing review are split by owner: a contradicting callback is a warning of the
  ledger of its payment; a callback that matched no payment belongs to its processor integration
  and is listed by `GET /v1/processor-integrations/{code}/review-items`, not by any ledger's
  verifier run. There is no review workflow yet.
- Processor integrations are immutable: changing an integration's base URL or secret reference,
  or disabling it, needs a new integration code (and new per-ledger processors) for now.
- One capture per payment; the uncaptured remainder of a card authorization is recorded but has
  no ledger effect.
- A payment's outcome can remain unknown while its processor does not answer inquiries. Inquiries
  have their own circuit breaker; while it is open, resolution is deferred (with exponential
  backoff per payment, capped by `ledgerline.payments.resolver.max-delay`) and resumes when the
  breaker half-opens. There is no per-processor inquiry budget beyond the resolver's batch size.
- An authorization of which the processor has no record after the settle window (default 30s) is
  failed, never re-sent, and fenced with a cancel under its key. This relies on the processor
  treating a cancel of an unknown key as a tombstone; a processor that cannot would leave a late
  authorization without a payment. Reconciliation would not find it: settlement reports list
  captures and refunds, not authorizations.
- A capture posting needs an open accounting period at capture time. Without one, the capture's
  outcome cannot be recorded, the attempt stays pending and crash recovery resolves it once a
  period is open.
- A processor answer that arrives after its attempt was recovered as interrupted is ignored; the
  resolver's inquiry decides the outcome.
- The sweep that captures AUTOMATIC payments left authorized by an interrupted request covers card
  payments only (wallet captures complete inside one database transaction).
- Merchants and processors are immutable once created: no fee schedule change, disabling or URL
  change through the API.
- Payment replays return the current state rather than the first response; the status code can
  differ between the first request and a replay (ADR-0019).
- Balance rebuild repairs only accounts whose rows differ, locking them in ascending order; a
  rebuild of a very large ledger scans all of its entries and has not been measured.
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
- Adjustments that touch no protected account (bank cash, settlement clearing, payouts in
  transit, merchant payables) are posted directly by a key with `ledger:post`; only protected
  adjustments need maker-checker approval.
- Approval principals are API keys, not people. Two keys held by one person defeat maker-checker;
  real four-eyes needs human identities, which do not exist yet. Protected adjustments and
  write-offs made before the approval policy was introduced are not required to reference an
  approval (the verifier checks only those after `approval_policy.protected_from`).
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
- No UI. Processors are simulated by the `processor-simulator` subproject.

### Events

- Publication starts with migration V22. Facts recorded earlier have no events and no historical
  export exists (ADR-0024).
- Events are at least once: a relay crash between an acknowledgement and marking the row
  publishes it again. Consumers deduplicate; external consumers must do the same by event id.
- One relay publishes per database. Its throughput has not been measured.
- A row that cannot be serialized or published blocks every row behind it until it is fixed, to
  keep per-aggregate order. The backlog metrics and the runbook cover it.
- A consumer record whose dead-letter publication fails is retried in place and its partition does
  not advance until the dead-letter topic accepts it.
- A relay started while the Schema Registry is unreachable publishes nothing until the registry
  returns. Consumption during a registry outage is not tested.
- Events written by scheduled jobs (expiry, resolution, callback retries) carry a random
  correlation id; only HTTP requests propagate `X-Correlation-Id`.
- Published outbox rows, inbox rows and dead-letter replay records are kept indefinitely; the
  retention policy is deferred.
- The merchant activity projection is eventually consistent; its lag is exposed but not bounded.
- Kafka runs as a single KRaft node with replication factor 1 in Compose and tests; no multi-broker
  or failover behaviour of Kafka itself is tested.

## Operational

- `/actuator/health` shows only the overall status; component status is not exposed.
- Application connections start with `lock_timeout` 5s, `statement_timeout` 30s and
  `idle_in_transaction_session_timeout` 60s (ADR-0015). Connections opened outside the
  application datasource, such as Flyway's and operators' sessions, keep the server defaults.
- The hold expiry job runs on every application instance; concurrent runs skip each other's
  locked holds rather than coordinating. Its batch size and schedule are configuration, not
  measured.
- The outbox relay's leadership connection is opened outside the pool and keeps the server's
  timeout defaults.
- The Compose environment is for local development only: credentials come from a local `.env`
  file with development values, there is no TLS, and PostgreSQL is tuned with image defaults.
- The role initialisation script runs only when the PostgreSQL data volume is first created.
  Changing role definitions requires `docker compose ... down -v`, which deletes local data.

## Fault injection and recovery

- Every recovery time in the fault-injection reports, BENCHMARKS.md and OPERATIONS.md comes from
  one local Docker Desktop host (Windows, 8 CPUs, 11.7 GiB for containers). They are observations,
  not benchmarks or service levels.
- PostgreSQL and Kafka are single nodes in every environment. There is no replica, failover or
  partition-tolerant broker cluster; scenarios cover restarts and network faults of those single
  nodes, not node replacement.
- Toxiproxy runs as a Compose service rather than through its Testcontainers module, because the
  application under test runs in Compose too (ADR-0043).
- Fault timing is seeded but runs on real threads against real timeouts, so the state a fault
  interrupts varies between runs. A scenario proves recovery from the state it reached.
- During PostgreSQL faults, client requests mostly blocked until the fault cleared and then
  succeeded, instead of failing; few operations observed an error. The scenarios therefore prove
  convergence after the fault more than client-visible failure handling during it.
- A request that cannot get a database connection answers 500 `INTERNAL_ERROR`, not 503 with
  `Retry-After`; clients cannot tell an outage from a defect by the status alone.
- The fault-injection topology disables the settlement and payout schedulers and drives those jobs
  through the API, so the scenarios control when they run.
- Payouts are assembled only for payout dates up to today in UTC. When the settlement date of a
  workload run is later than today (a run on a weekend), the cycle assembles no payouts and the
  payout and bank-status steps are not exercised in that run.
- WAL archiving writes to a local Docker volume and base backups to another volume on the same
  host. There is no off-host copy, retention policy or encryption of backups.

## Webhooks

- Delivery is at least once. A worker that stops after the receiver answered but before the result
  is recorded causes the webhook to be sent again once its lease expires; receivers must
  deduplicate by event id. Ordering is not guaranteed.
- Webhook endpoints are managed with `ledger:admin` keys. Merchants do not have their own API keys
  yet, so they cannot manage their endpoints themselves.
- The retry schedule spans about 69 hours nominally (68.6 h) and at most 82.3 hours with jitter,
  plus attempt time.
- A delivery failed with `ATTEMPTS_EXHAUSTED_UNRECORDED` stays a CRITICAL review item until it is
  redelivered; there is no workflow to acknowledge it otherwise.
- Encryption keys for signing secrets come from configuration. There is no managed key store and
  no job that re-encrypts existing secrets under a new key; rotating each endpoint's signing secret
  is the way to move secrets to a new key.
- Delivery rows and attempts are kept indefinitely; there is no retention job.
- The send-time address check covers DNS rebinding and redirects but not an outbound proxy or a
  network egress policy; neither is configured.
- The OpenAPI document lists webhooks in its `webhooks` section with the envelope only; the full
  bodies are specified by the JSON Schemas in `docs/api/webhooks/`.
- The TypeScript verification snippet in `docs/api/WEBHOOKS.md` is not run by the build (the Java
  snippet is compiled and tested from the document).

## Settlement

- Settlement jobs run synchronously in the thread that launches them: an administrator's launch
  holds its HTTP request open until the batch is closed, and the scheduler runs batches one after
  another.
- The settlement job's reader reads payments data through the payments module's views
  (`payment_intents_view`, `payment_refunds_view`), in one query with an anti-join against
  `settlement_items`; a change to those views must be made together with the reader.
- The cutoff guard lives in `SettlementJobService.launchAfterCutoff`, which the API uses: a
  settlement date whose last cutoff has not passed is refused with 422 `INVALID_SETTLEMENT_JOB`.
  The scheduler calls the unguarded `launch`, but only for dates it has computed as due, so it
  never asks for an early one. A future caller of `launch` must not pass an early date: a batch
  assembled early would close without items recorded after the launch, which would then settle
  late in the next batch.
- Saturdays and Sundays are the only weekend days, and each processor has one cutoff per day.
- No fee is returned when a refunded capture is settled; refund fees are either charged with the
  capture formula or not at all.
- Bank cash is not posted at settlement: settlement clearing holds each closed batch's net until a
  bank statement line deposits it. Settlement transactions cannot be reversed; corrections are
  adjustments, for example a write-off of a reconciliation break.
- Spring Batch job history is never deleted.
- The simulator records an operation's time when it applies it, not the time Ledgerline records
  it, so items near a cutoff can fall on different trade days in the two systems; the simulator's
  report shows those as timing differences, which is realistic for reconciliation but means a
  zero-discrepancy report matches Ledgerline exactly only away from cutoffs.
- The simulator's settlement reports are synthetic (a CSV format of this project, format
  version 1 in its header line), not any real processor's format.

## Payouts

- Payout destinations are synthetic tokens (`dtok_` and 24 characters) with the last four digits;
  there is no vault of real bank details, and no bank connectivity. The instruction file
  (`LLPAYOUT-1`) and the simulator's status file (`LLPAYOUTSTATUS-1`) are formats of this project,
  not any bank's.
- `PAID` posts nothing, so payouts in transit holds every paid payout until a bank statement line
  debiting it is matched (`PAYOUT_CLEARED`). Outcomes come from reconciled status files or from an
  administrator through the API.
- By default card items are paid once their settlement batch is closed, before the processor's
  deposit is reconciled: the platform advances money it has not yet seen in the bank. A ledger can
  require the matched deposit first (`requireReconciledSettlement`); wallet items are unaffected.
- A merchant whose payable is lower than its eligible items (for example after an adjustment
  posted outside payments) is carried forward with reason `INSUFFICIENT_BALANCE` rather than paid
  partially. Negative items stay with the positive ones; there is no netting across currencies
  and no separate recovery of a negative balance.
- Payout jobs run synchronously in the launching thread, like settlement jobs. Each ledger,
  currency and payout date is assembled once: items that become eligible after that date's
  assembly wait for the merchant's next payout date. The scheduler assembles a date after
  `assemble-after` (18:00 UTC by default) and catches up `catch-up-days` calendar days.
- A weekly payout on a holiday moves to the next business day; the schedule has no monthly or
  custom cadence, no instant payouts and no reserves.
- A payout write rejected at commit as inconsistent (`LL152`) is answered with 500
  `PAYOUT_INTEGRITY_VIOLATION` and recorded as an integrity incident; resolving one only records
  what a person did; nothing repairs the payout automatically.
- The payout file directory is local to the instance; nothing copies files to a bank or a shared
  store.

## Reconciliation

- The CSV file formats are synthetic formats of this project. Bank statements are also accepted
  as a subset of camt.053.001.08 ([RECONCILIATION.md](api/RECONCILIATION.md)); elements outside
  the subset are rejected. BAI2 and NACHA are only mapped in a note; nothing parses them.
- Continuous integration validates camt.053 statements against Ledgerline's own subset schema
  only. Conformance with the official ISO 20022 schema is checked manually and locally
  (`officialCamtSchemaCheck`, outside `check`); Ledgerline makes no ISO 20022 conformance or
  certification claim.
- A line whose reference leads nowhere is matched automatically only when it and its candidate are
  mutually unique; otherwise it is an `AMBIGUOUS_MATCH` break with stored candidates. The matching
  window counts weekdays and treats holidays as business days. Many-to-one candidates (a deposit
  covering several batches) are never matched automatically; they can be matched manually through
  an approval. A manual match must be one of the stored candidates: a set of subjects an operator
  assembles that the matching did not propose (for example one beyond the candidate pool limit) is
  resolved outside Ledgerline (`EXTERNAL_FIX`). Manual matching exists for bank statement breaks
  only; an ambiguous settlement report line is resolved as `EXTERNAL_FIX` or `FALSE_POSITIVE`.
- One bank account per ledger and currency; statement opening balances are not posted, only used
  as the anchor of the cash check. Interest and other bank-originated movements are unexpected
  lines until an operator writes them off with an adjustment.
- A settlement report for a date whose batch is not closed yet (or that has no batch) is
  reconciled against no items: its rows are `UNEXPECTED_IN_REPORT`. Reports are expected after
  settlement closes.
- A deposit booked with a wrong amount is a `DEPOSIT_AMOUNT_MISMATCH` break; bank cash then moves
  only through a write-off adjustment, and the settlement batch stays undeposited (a review item
  after the threshold).
- A whole file is reconciled in one database transaction; files are capped at 10 MiB. File bytes
  are kept in the database without a retention policy.
- Write-offs and manual matches need an approval by a second key; other break resolutions
  (`EXTERNAL_FIX`, `FALSE_POSITIVE`) are made by any `ledger:admin` key alone.
- The simulator's bank statement route takes the paid payouts in the request; it does not read
  the simulator bank's own payout records.
- Wallet top-ups and other postings that move bank cash outside reconciliation are not matched to
  bank lines. Once a ledger reconciles bank statements, they appear as a MEDIUM review item
  (`bank_cash_other_movements`) and the bank's own lines for them are `UNEXPECTED_CREDIT` breaks.
- Rows record the rule set version that produced them, but files are never re-reconciled under a
  newer rule set: a rule change applies only to files processed after the upgrade. Rows from before
  versioning carry the initial version `recon-1`.
- Accuracy against the simulators' labels, including matching under degraded references, is
  measured on generated data only; its subjects change between runs because payment ids are random.

## Build and tooling

- The compiler runs with `-Xlint:all` but warnings are not yet treated as errors.
- Integration tests require a reachable Docker daemon.
- Gradle may download a Java 21 toolchain on first build if none is installed locally.

## What Ledgerline does not claim

- **Regulatory compliance.** No compliance with any regulation or standard is claimed. The FDIC's
  custodial-account recordkeeping rule (89 FR 80135, proposed 12 CFR Part 375) is a proposal, not
  a final rule, and the 2024 joint statement on bank-fintech arrangements created no new
  requirements. Nothing built implements a regulatory requirement.
- **Ownership from account titles.** "FBO" titling indicates an agency relationship; it does not
  prove ownership. Ledgerline has no beneficial-owner model yet.
- **Exactly-once delivery.** Events and webhooks are delivered at least once; only the business
  effect of a consumer happens once.
- **Nacha conformance.** Payout instructions and status files are synthetic formats. Returns use a
  small synthetic reason set, not ACH return codes, with no banking-day return window; ACH
  reversals and reinitiation are not modelled. `PAYOUT_REVERSAL` is a ledger reversing entry, not
  an ACH reversal.
- **Completeness from balanced books.** Balanced books (every transaction sums to zero, the trial
  balance is zero) do not prove that every external movement was recorded or that each was
  classified correctly. Completeness depends on item-level matching and on feed controls; today
  the controls are per file (trailer counts and totals, opening plus lines equals closing,
  duplicate files by content hash). Statement-period continuity across files and count and gross
  controls across sides are not checked.
- **Production use.** Ledgerline has not processed real money; every figure in this repository
  comes from synthetic data on one local machine.

## Scope

See the non-goals in [PRODUCT_REQUIREMENTS.md](PRODUCT_REQUIREMENTS.md): no real bank or card
network connectivity, no compliance claims, and only a subset of camt.053 is supported.
