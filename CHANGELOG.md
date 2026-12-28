# Changelog

All notable changes to this project are documented in this file. The format is based on
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- A roadmap in the README, in order, from the cutoff and reconciling-item proof to the final audit.
- `DocumentationClaimsTest`: the README and docs/ may state a claim the project must never make
  (regulatory compliance, exactly-once delivery, Nacha conformance, production readiness) only in a
  section on what is not claimed; the build fails otherwise.
- Planned requirements FR-40 to FR-50 (cutoff model, reconciling items, feed continuity and count
  and gross controls, break taxonomy, multi-way views, beneficial owners and titling evidence, daily
  ownership proof, standardized export, independent verifier, bitemporal as-of queries, ACH
  returns and reversals) and planned invariants INV-53 to INV-59; none is built yet.
- ADR-0046 to ADR-0050: proof over asserted state, the cutoff and reconciling-item model,
  beneficial ownership and titling evidence, independent verifier isolation, and regulatory
  positioning (accepted as direction, implementation pending).
- Fault injection against the running system: hardened multi-stage images of `ledger-service` and
  `processor-simulator` (pinned base digests, non-root, layered, container-aware heap, health
  check), a Compose topology (`docker/chaos/compose.chaos.yaml`) with Toxiproxy in front of every
  dependency, and a `chaosTest` suite that kills, restarts, slows and partitions PostgreSQL, Kafka,
  the Schema Registry, the processors, the webhook receiver and the application itself, then
  checks recovery with a single correctness oracle (verifier, balance rebuild, trial balance,
  duplicate effects, processor agreement, outbox and consumer completeness, projection health,
  webhook delivery, batch jobs). The oracle has a self-test that corrupts a database and requires
  every check to fail.
- Backup and point-in-time restore drill: WAL archiving and `pg_basebackup`, restore to an instant
  into a fresh server, an application instance verified against the restored database, data lost
  after losing the primary measured, and a disaster-recovery runbook in OPERATIONS.md.
- `./gradlew :ledger-service:chaosDemo`: a narrated, cross-platform failure demo
  ([docs/DEMO.md](docs/DEMO.md)).
- Every manual adjustment needs an executed approval unless it touches no protected account and
  its debits per currency stay within the ledger's threshold (migration V35, append-only
  thresholds written only by the database owner; 0 when none is recorded). Enforced by the posting
  engine, a deferred database check and the verifier.
- A bank statement line can be matched manually to several settlement batches or payouts that sum
  to it, through an approval (migration V36); each batch or payout is matched at most once across
  all lines.
- The simulator lists its authorizations (`GET /admin/authorizations`) and can run as a webhook
  receiver for tests (`SIMULATOR_ROLE=webhook-receiver`).

- ISO 20022 camt.053.001.08 bank statements (a documented subset) are ingested as a second
  `BANK_STATEMENT` format beside the project's own format. Files are read with a hardened
  streaming XML parser (no DTDs, no external entities or schemas) and validated against
  Ledgerline's own subset schema, which is not the official ISO 20022 schema; an optional
  `officialCamtSchemaCheck` Gradle task validates generated statements against a locally obtained
  official schema that is never committed. The simulator emits both formats.
- Matching when references degrade (migration V33): lines without a usable reference are matched
  by amount, value-date window and integration hint, automatically only when line and subject
  choose each other uniquely; a deposit booked as one line for several batches is proposed as a
  bounded many-to-one candidate; every other plausible case opens an `AMBIGUOUS_MATCH` break with
  its stored, immutable candidates. The simulator degrades references (missing, truncated,
  mistyped, merged) and labels the truth separately.
- Maker-checker approvals (migration V34): adjustments touching bank cash, settlement clearing,
  payouts in transit or a merchant payable, break write-offs and manual matches of ambiguous lines
  are proposed with `POST /v1/ledgers/{ledgerId}/approval-requests` and executed once by a
  different API key with the new `ledger:approve` scope; requests expire. The database refuses a
  protected adjustment without an executed approval and an approval decided by its requester.
  Events `ApprovalRequested` and `ApprovalDecided`. The verifier checks protected adjustments,
  write-off approvals, the separation of requester and approver, and that every ambiguous break
  has candidates, and reports overdue ambiguous breaks (HIGH) and approvals near expiry (MEDIUM).
- Every reconciliation classification, match candidate and break records the `rule_set_version`
  that produced it (migration V32); break events carry it.
- Matching accuracy under degraded references is measured against the simulator's labels for
  three seeds, three degradation rates and both statement formats.

### Changed

- The README and product requirements state the product direction, proof over asserted state, as
  a direction: what is built, what supports it and what is planned are listed separately.
- README and known limitations gain a section on what Ledgerline does not claim (regulatory
  compliance, ownership from account titles, exactly-once delivery, Nacha or ISO 20022
  conformance, completeness from balanced books, production use).
- Payout documentation distinguishes a bank return from an ACH reversal: `PAYOUT_REVERSAL` is the
  ledger's reversing entry, not an ACH reversal.
- ADR-0006 states that each event's effect is applied at most once, as INV-09 does.
- The payment verifier counts an applied processor callback as confirmation of an authorization
  or capture whose request outcome was unknown, so a payment resolved by callback after a crash is
  no longer reported as unconfirmed.
- Business calendars reject time zones that the database does not list (for example offset ids
  such as `+06:00`) with `422 INVALID_CALENDAR` instead of failing with 500.
- A settlement, payout or inbound file job left running by a process that was killed is marked
  failed and resumed by the next launch or restart of the same batch, date or file, instead of
  blocking it as already running. Restarting such an execution by id is no longer refused.
- `WRITTEN_OFF` breaks and protected adjustments can no longer be resolved or posted directly;
  they answer `422 RESOLUTION_REQUIRES_APPROVAL` and `422 ADJUSTMENT_REQUIRES_APPROVAL` and go
  through an approval request. `ReconciliationBreakResolved` gains an optional
  `approval_request_id`.
- Scheduled verification visits ledgers least recently verified first, never-verified ledgers
  before all others, a bounded number per tick.

### Added

- File ingestion and reconciliation (migration V31). Inbound files (`SETTLEMENT_REPORT`,
  `PAYOUT_STATUS`, `BANK_STATEMENT`) are uploaded with `POST /v1/ledgers/{ledgerId}/inbound-files`
  or picked up by a directory poller, registered once by SHA-256, validated whole (text rules,
  header, trailer count and total, checksum, statement balance) and staged into immutable lines;
  a failing file is `REJECTED` and stages nothing. A restartable Spring Batch job reconciles each
  file. Settlement reports are matched to settlement batch items by processor key (`MATCHED`,
  `TIMING` resolved automatically, `MISSING_IN_REPORT` after a grace period, `DUPLICATE`,
  `AMOUNT_MISMATCH`, `FEE_MISMATCH`, `UNEXPECTED_IN_REPORT`). Payout status files drive payout
  outcomes through the payout service; lines whose amount or state do not fit are breaks and change
  nothing. Bank statements post bank cash only for matched lines: `BANK_DEPOSIT` (bank cash against
  settlement clearing), `PAYOUT_CLEARED` (payouts in transit against bank cash) and `BANK_FEE` for
  configured fee rules, through the new system roles `BANK_CASH` and `BANK_FEE_EXPENSE`; other
  lines open breaks, and a cash check against the closing balance opens `CASH_BALANCE_DIFFERENCE`.
  A break register (`GET /v1/ledgers/{ledgerId}/reconciliation-breaks`, resolve with
  `AUTO_TIMING`, `MATCHED_LATER`, `WRITTEN_OFF` linked to a bank cash adjustment, `EXTERNAL_FIX`
  or `FALSE_POSITIVE`), a daily summary, and reconciliation settings with
  `requireReconciledSettlement`, which holds card payout items until their batch deposit is
  matched. Events `InboundFileIngested`, `ReconciliationBreakOpened` and
  `ReconciliationBreakResolved` with outbox completeness. The verifier checks the settlement
  clearing and bank cash equations, one statement line per bank transaction, one match per batch
  and payout, and fully classified files, and reports undeposited batches, uncleared payouts, old
  breaks and cash differences as HIGH review items. Formats in `docs/api/RECONCILIATION.md`;
  metrics and runbooks in `docs/OPERATIONS.md`.
- The processor simulator produces bank statements with seeded discrepancies (short, split, late,
  missing and duplicate deposits, unexpected credits and debits, unexplained fees) and a label
  file.
- A payout returned for a closed, invalid or frozen destination marks the merchant's destination
  invalid (migration V28); assembly carries the merchant forward until the destination token
  changes.
- Payout writes the database rejects as unfunded answer `409 INSUFFICIENT_MERCHANT_BALANCE`; ones
  it rejects as inconsistent answer `500 PAYOUT_INTEGRITY_VIOLATION` and record a CRITICAL payout
  integrity incident (migration V29, `GET /v1/ledgers/{ledgerId}/payout-incidents`).
- The settlement reader and the payments and settlement verifier queries read other modules
  through read-only views (migration V30); the table-ownership allowlist is empty.

- Merchant payouts (migration V27). Payout settings per merchant
  (`PUT`/`GET /v1/merchants/{merchantId}/payout-settings`: `DAILY` or `WEEKLY` schedule on a
  business calendar, lag to arrival, minimum payout, a synthetic destination token and last four
  digits, payouts enabled, wallet hold in business days). Card captures, wallet captures, wallet
  fees and refunds that moved a merchant payable become payable items with their signed amount,
  card items once their settlement batch is closed and wallet items after the hold. A Spring Batch
  assembly job creates one payout per merchant and payout date from its eligible items, posting
  `PAYOUT` from the merchant payable to the new system-role account `PAYOUTS_IN_TRANSIT` (added to
  the chart of accounts and to existing ledgers); amounts below the minimum, non-positive sums,
  disabled merchants and unfunded payables carry forward. A file job writes one deterministic
  instruction file per ledger, currency and date (`LLPAYOUT-1`, SHA-256 recorded,
  `GET /v1/payout-files/{id}`) and submits its payouts. Outcomes `POST /v1/payouts/{id}/paid` and
  `/returned`, and `POST /v1/payouts/{id}/cancel` before submission; cancel and return post
  `PAYOUT_REVERSAL` and release the items for a later payout. Jobs through a scheduler
  (`ledgerline.payouts.scheduler.*`) or `POST /v1/payout-jobs`, with `GET` and restart by
  execution id; payouts listed by `GET /v1/ledgers/{ledgerId}/payouts` and shown with their items
  by `GET /v1/payouts/{id}`; `GET /v1/merchants/{merchantId}/payout-balance`. Database triggers
  keep each source transaction in at most one active payout, admit only eligible items with their
  exact amount, and keep payout totals, postings, funding, files and the lifecycle exact. Payout
  events (`PayoutCreated`, `PayoutSubmitted`, `PayoutPaid`, `PayoutReturned`, `PayoutCanceled`) on
  `ledgerline.payouts` with outbox completeness, and `payout.created`, `payout.paid`,
  `payout.returned` and `payout.canceled` merchant webhooks with a JSON Schema. The verifier checks
  one active payout per source, payout totals and postings, the merchant payable and payouts in
  transit equations and file totals, and reports overdue submitted payouts and unpaid eligible
  items as HIGH review items. Payout metrics and runbooks in `docs/OPERATIONS.md`; file formats in
  `docs/api/PAYOUTS.md`.
- The processor simulator includes a bank that validates payout instruction files and answers with
  a status file with seeded outcomes (returns, altered amounts, missing, extra and duplicate lines)
  and a ground-truth label file (`POST /admin/payout-files`, `:processor-simulator:processPayoutFile`).
- Cross-module reads go through read-only views owned by the source module; a build test rejects
  new SQL references to another module's tables.
- Settlement batches and processor fees (migration V26). Business calendars with a time zone and
  holidays (`POST /v1/business-calendars`, `GET /v1/business-calendars/{code}`,
  `PUT`/`DELETE /v1/business-calendars/{code}/holidays/{date}`), settlement terms
  (`PUT`/`GET /v1/processor-integrations/{code}/settlement-terms/{currency}`: calendar, cutoff
  local time, lag in business days) and processor fee schedules
  (`PUT`/`GET /v1/processor-integrations/{code}/fee-schedules/{currency}`: basis points rounded
  HALF_EVEN plus a fixed amount, capped at the item's gross; refund fees `NONE` or `CHARGE`). A
  Spring Batch job (Spring Batch 6.0.7, job repository in schema `batch` created by migration)
  assigns each processor's captured and refunded card items to one batch per currency and
  settlement date in chunks, then closes the batch and posts one `SETTLEMENT` transaction from the
  processor receivable to the new system-role accounts `SETTLEMENT_CLEARING` and
  `PROCESSOR_FEE_EXPENSE` (added to the chart of accounts and to existing ledgers), for either sign
  of the net. Jobs are restartable and launched after each cutoff by a scheduler
  (`ledgerline.settlement.scheduler.*`) or by `POST /v1/settlement-jobs` (only after the batch's
  last cutoff); `GET /v1/settlement-jobs/{executionId}` and `POST
  /v1/settlement-jobs/{executionId}/restart`; concurrent launches of one batch are refused. Batches
  are listed by `GET /v1/ledgers/{ledgerId}/settlement-batches` and shown with their items by `GET
  /v1/settlement-batches/{batchId}`. Database triggers keep each item in one batch, items
  immutable, closed batches final and their totals and postings exact. `SettlementBatchClosed` is
  published on `ledgerline.settlement`. The verifier checks one settlement per source, batch
  totals, settlement postings and the processor receivable equation, and reports items unassigned
  past their settlement date as HIGH review items. Settlement metrics and runbooks in
  `docs/OPERATIONS.md`.
- The processor simulator keeps a record of applied captures and refunds and generates settlement
  reports (CSV with header and trailer) with seeded discrepancies and a ground-truth label file
  (`POST /admin/settlement-reports`, `:processor-simulator:generateSettlementReport`).
- Signed merchant webhooks (migration V24). Endpoints per merchant
  (`POST /v1/merchants/{merchantId}/webhook-endpoints`, list, detail, `PATCH`; scope
  ledger:admin, creation idempotent) subscribe to public event types: `payment.authorized`,
  `payment.captured`, `payment.canceled`, `payment.declined`, `payment.failed`,
  `payment.expired`, `payment.refunded`, `payment.partially_refunded`, `refund.succeeded`,
  `refund.failed`, plus `webhook.ping` on request (`POST /v1/webhook-endpoints/{id}/test`).
  Signing secrets (`whsec_`, 32 random bytes) are returned once and stored encrypted with
  AES-256-GCM under configured keys (`ledgerline.webhooks.encryption-keys`, `active-key-id`);
  rotation (`POST /v1/webhook-endpoints/{id}/secret-rotations`) keeps the previous secret signing
  for 24 hours. A consumer of `ledgerline.payments` fans events out into one delivery per
  subscribed endpoint and event, storing the exact body; a dispatcher claims due deliveries with a
  lease, sends them outside any database transaction with an HMAC-SHA256
  `Ledgerline-Signature` header, and records each attempt. Failures are retried after 1 m, 5 m,
  30 m, 2 h, 6 h, 12 h, 24 h and 24 h (spread by up to 20%; nine attempts over about 69 hours nominal, at most 82.3 hours with the spread); 410 disables the endpoint, repeated
  failures disable it and cancel its pending deliveries; failed or canceled deliveries can be
  redelivered (`POST /v1/webhook-deliveries/{id}/redeliveries`). Delivery history with every
  attempt: `GET /v1/merchants/{merchantId}/webhook-deliveries` (keyset paginated) and
  `GET /v1/webhook-deliveries/{id}`. URLs must be `https` on public addresses; addresses are
  checked at registration and again on every send, the connection is pinned to the checked
  address, and redirects are not followed. Public contract in `docs/api/WEBHOOKS.md` with JSON
  Schemas in `docs/api/webhooks/` and the OpenAPI `webhooks` section; webhook metrics and
  runbooks in `docs/OPERATIONS.md`.
- `PaymentStatusChanged` and `RefundStatusChanged` gain optional `payment_created_at` and
  `external_reference` (and `refund_created_at` for refunds), with defaults, so webhook bodies
  carry them.
- Review severity escalation: payments in flight past
  `ledgerline.payments.verification.in-flight-escalation` (2 h by default) are reported as HIGH
  instead of MEDIUM.

### Changed

- Webhook deliveries store the attempt cap of their cycle; a delivery whose last attempt was sent
  but never recorded fails at claim time without another request
  (`ATTEMPTS_EXHAUSTED_UNRECORDED`, a CRITICAL review item) instead of being sent after every lease
  expiry (migration V25).
- The webhook HTTP client never uses a proxy: its sockets are created without consulting the JVM's
  proxy selector, so SOCKS and system proxy settings cannot route a request around the address
  check.
- `WEBHOOKS.md` states that a signing secret is returned exactly once and that a lost secret
  requires rotation.
- The startup check of the runtime database role runs as soon as the application datasource is
  created, before any other component connects.
- Ledger creation adds a `PROCESSOR_FEE_EXPENSE` account; the chart of accounts has 10 accounts.
- Every Schema Registry subject uses FULL_TRANSITIVE compatibility: a schema may only add or
  remove fields that have defaults, and must stay compatible with every registered version, so
  projection rebuilds can read the whole topic history.

- Event backbone (migrations V22 and V23). Every posted transaction, payment and refund
  transition, FX conversion and period close writes an Avro event to `outbox_events` in the same
  transaction; deferred triggers reject a commit that lacks its event or an event without its fact,
  and outbox rows are append-only apart from their publication state. A single relay per database,
  elected through a session advisory lock, publishes unpublished rows in insertion order to Kafka
  (`ledgerline.ledger.transactions`, `ledgerline.payments`, `ledgerline.fx`, `ledgerline.periods`)
  with an idempotent producer and the aggregate id as key, serializing against schemas registered
  in a Confluent Schema Registry under BACKWARD compatibility (`./gradlew registerSchemas`).
  Consumers apply each event at most once through an inbox written in the effect's transaction,
  acknowledge offsets only after the commit, park events that arrive ahead of their predecessor,
  and send records that cannot be read or keep failing to `<topic>.dlt`;
  `GET /v1/admin/dead-letters` lists them and `POST /v1/admin/dead-letter-replays` replays them
  once each. The first consumer is the merchant activity projection
  (`GET /v1/merchants/{merchantId}/activity`, keyset paginated, with its lag), rebuildable from
  the earliest offset with an atomic switch (`/v1/admin/projections/merchant-activity`) and
  checked against the payment tables by a health report. Metrics for the outbox backlog and age,
  relay publication, errors, batch latency and leadership, consumer outcomes, dead letters,
  projection lag and Kafka client metrics. `X-Correlation-Id` is carried into events. Docker
  Compose gains Kafka (KRaft) and Schema Registry services.
- Projection and relay runbooks in `docs/OPERATIONS.md`.

- Review-item severities: verifier warnings and integration review items carry a severity
  (CRITICAL for contradicting callbacks; HIGH for unconfirmed fences and callbacks unmatched past
  their retry window; MEDIUM for callbacks pending too long and payments in flight past the
  recovery threshold), the gauge `ledger_review_items{severity}` counts open items across the
  database, and `docs/OPERATIONS.md` lists alert conditions. Violations remain reserved for
  invariants the system guarantees.

- Processor integrations (migration V21): `processor_integrations` holds each external processor
  endpoint once for all ledgers (code unique across the database, base URL, the configuration key
  name of its callback signing secret, enabled flag); `POST /v1/processor-integrations`,
  `GET /v1/processor-integrations/{code}` and `GET /v1/processor-integrations/{code}/review-items`
  (scope ledger:admin with a key not restricted to a ledger). Per-ledger processors now reference
  an integration (`POST /v1/ledgers/{ledgerId}/processors` takes `integrationCode` instead of
  `code` and `baseUrl`), and callbacks are received at `/v1/processor-callbacks/{integrationCode}`
  and attributed to exactly one integration. Existing processors and callbacks are migrated to
  one integration per code; the migration stops if processors sharing a code have different base
  URLs. Callbacks that match no payment are listed per integration instead of being reported to
  every ledger with a processor of that code.
- Upgrade-path tests: `UpgradePathIT` restores databases recorded at earlier migrations
  (`upgrade/V<n>.sql`, populated through the API by representative flows), migrates them to the
  latest version and requires a clean verifier; `generateUpgradeFixture` records a new fixture.
- ADR-0023: applied migrations are append-only; the V20 exception is recorded.
- Gradle test tasks stop after a configurable 45 minutes, and owner-role test connections carry
  a 10 s lock timeout.

- Verifier checks for refunds (the refunds that have not failed stay within the captured amount,
  the payment status follows the succeeded refunds, each succeeded refund has exactly one
  matching `REFUND` posting and no other refund has one) and for the exact state agreement of
  wallet payments and their holds; warnings for callbacks needing review, callbacks pending too
  long and failed authorizations whose fence is unconfirmed. Invariants INV-21 to INV-26.
- Authorization expiry (migration V20): `authorization_expires_at` on payments, set once when the
  payment is authorized (card: first request plus `ledgerline.payments.card-authorization-validity`;
  wallet: the hold's expiry); payment status `EXPIRED`; a payments expiry job that expires card
  payments without a ledger effect and wallet payments together with their hold; captures at or
  after the expiry refused with 409 `PAYMENT_AUTHORIZATION_EXPIRED`; holds owned by a payment
  (`managed_by`) are skipped by the generic hold-expiry job and refused by the generic hold API
  (409 `HOLD_MANAGED_BY_PAYMENT`); the database and the verifier require payment and hold states
  to match exactly. The simulator refuses captures after its authorization validity window.
- Processor callbacks (migration V19): `POST /v1/processor-callbacks/{processorCode}`, signed with
  HMAC-SHA256 over timestamp and body under a per-processor secret from configuration, with a
  5-minute replay window; verified deliveries are stored in a durable inbox before they are
  acknowledged, deduplicated by event id, applied through the same outcome logic as an inquiry,
  never overriding a definite outcome (contradictions are kept as `CONFLICT`), and retried when
  processing fails or the named request is not found yet (ADR-0022). The simulator sends signed
  callbacks with scriptable duplicate, held (out-of-order), delayed, conflicting and suppressed
  delivery.
- Refunds (migration V18): several partial refunds per captured payment, card refunds through the
  payment's processor under the two-transaction protocol and wallet refunds credited at once;
  refunds in progress or of unknown outcome reserve their amount, a database check keeps the
  refunds that have not failed within the captured amount, and only a confirmed refund posts a
  `REFUND` transaction; payment statuses `PARTIALLY_REFUNDED` and `REFUNDED`;
  `POST /v1/payments/{paymentId}/refunds`, `GET /v1/refunds/{refundId}`; fees are not refunded.
- Payment orchestration (migration V15): merchants and processors (admin endpoints), payment
  intents for CARD through a processor and WALLET through ledger holds, with authorize, capture
  (once, partial allowed) and cancel, automatic or manual capture, attempts and a timeline;
  `POST /v1/payments`, `POST /v1/payments/{paymentId}/capture`, `POST /v1/payments/{paymentId}/cancel`,
  `GET /v1/payments/{paymentId}`.
- Two-transaction execution protocol with outcome classification (definite, not sent, rejected,
  unknown), resolution of unknown outcomes by inquiry to the same processor, crash recovery of
  interrupted requests, priority routing with a Resilience4j circuit breaker per processor, and
  fees at capture (ADR-0018).
- Payment idempotency keys bound to the payment operation; replays return the current payment
  (ADR-0019).
- Database enforcement of the payment state machine, write-once processor assignment and recorded
  outcomes, and of the ledger effects of captured payments (`LL090` to `LL106`).
- Processor simulator subproject with configurable, seeded failure modes (ADR-0020).
- Balance rebuild `POST /v1/ledgers/{ledgerId}/balance-rebuilds` (VERIFY or REPAIR) and
  `GET /v1/balance-rebuilds/{rebuildId}`, with an append-only audit record (migration V16).
- Verifier checks for payment ledger effects, card capture postings, processor assignment and
  wallet holds, and a warning for payments in flight past the recovery threshold.
- Account system role `FEE_REVENUE`; transaction kinds `PAYMENT_CAPTURE` and `PAYMENT_FEE`
  (`REFUND` reserved).
- A `mapped` tag on `ledger_database_backstop_rejections_total`.
- Architecture decision records 0017 to 0020.
- FX conversion `POST /v1/ledgers/{ledgerId}/fx-conversions` (idempotent) between two accounts
  of different currencies at a caller-supplied rate: four legs through role-identified FX position
  accounts, each currency balanced, target rounded HALF_EVEN, with rate, unrounded result,
  rounding mode and residual recorded in `fx_conversions` and recomputed by a deferred database
  check at commit (migration V14). `GET /v1/fx-conversions/{conversionId}` and
  `GET /v1/ledgers/{ledgerId}/fx-positions`.
- Account system role `FX_POSITION`, accepted by account creation and set on the template FX
  position account.
- Verifier check for FX conversion records, legs, arithmetic and rounding.
- Database rejections that back up a domain rule are translated to that rule's error and status
  through one path, counted in `ledger_database_backstop_rejections_total{constraint}` and logged
  once; a separate check `holds_captured_within_authorized` makes an excessive capture map to
  `CAPTURE_EXCEEDS_AUTHORIZED` (migration V13).
- Architecture decision record 0016.
- Holds: authorize, capture once (full or partial, as a separate posted transaction), release and
  scheduled expiry, with the hold lifecycle and its agreement with the authorization and capture
  transactions enforced in the database (migration V11).
- Reversals (exact mirror of a posted transaction, at most once, never of a reversal) and
  adjustments with a required reason, as new linked transactions (migration V9).
- Accounting periods: half-open UTC periods, non-overlapping per ledger, opened with each ledger
  for the current and next month; every new transaction needs an open covering period; closing in
  order records closing balances, without admitting postings after the close (migration V10).
- Account creation endpoint `POST /v1/ledgers/{ledgerId}/accounts`.
- One idempotency protocol for posting, reversal and hold operations, replaying the `Location`
  header (migration V12).
- Verifier checks for hold consistency, reversal mirrors, postings into closed periods and closing
  balances.
- Session defaults for `lock_timeout`, `statement_timeout` and
  `idle_in_transaction_session_timeout` on application connections; JUnit and Gradle test
  timeouts.
- Architecture decision records 0013 to 0015.
- Versioned REST API under `/v1` for ledgers, accounts, balances (current and historical),
  keyset-paginated entries, transactions, trial balance and verification runs, with RFC 9457
  problem-details errors, strict JSON handling, decimal-string money and request size limits.
- Idempotent transaction posting (`Idempotency-Key` required): one effect per key, byte-identical
  replays marked `Idempotent-Replayed: true`, 422 on reuse with a different request, bounded waits
  for in-flight duplicates; enforced in the database by deferred and row triggers (migration V7).
- API-key authentication with scopes (`ledger:read`, `ledger:post`, `ledger:admin`), optional
  ledger restriction, SHA-256 hashed secrets, an opt-in bootstrap key, and attribution of every
  transaction to the key that posted it (migration V6).
- Bounded retry of postings on deadlock, serialization failure and lock timeout.
- Invariant verifier on a REPEATABLE READ snapshot, on demand and scheduled, with recorded runs
  (migration V8) and a violation gauge.
- Prometheus metrics for posting, lock waits, idempotency, retries and verification.
- OpenAPI description committed as `docs/api/openapi.yaml`, checked against the application.
- Concurrency study task (`concurrencyStudy`) and a k6 smoke scenario (`load/k6/posting-smoke.js`).
- Architecture decision records 0009 to 0012.

### Changed

- FR-04 requires idempotency keys on every endpoint that creates a financial effect or is retried
  by an external client; ledger creation and verification runs need none.
- INV-13 is restated to cover FX rate, unrounded result, rounding mode and residual.
- Balance versions also count discarded pending entries.
- The runtime role may update only the sum and version columns of `account_balances`
  (migration V5); `normal_balance` and `allow_negative` stay bound to the account.
- `/actuator/health` no longer lists probe groups; `/actuator/info` requires an API key.

- Money and currency value types: `long` minor units, overflow-checked arithmetic, and parsing
  that rejects precision beyond the currency exponent.
- Ledger schema (migrations V2 to V4): currencies, ledgers, accounts, transactions, entries and
  account balances, with explicit per-table grants to the runtime role.
- Database enforcement of transaction balancing (deferred constraint triggers), entry and
  transaction immutability, entry currency and ledger membership (composite foreign keys), and a
  no-negative available-balance check.
- Posting engine with validation, ordered row locking at Read Committed, no-negative checks,
  append-only entries and materialized balance updates in one transaction.
- Balance queries: current, as of account version, as of effective time, trial balance and
  balance drift.
- Payments-platform chart-of-accounts template and ledger setup service.
- ArchUnit module boundary rules, jqwik property tests, database-level invariant tests,
  privilege tests and concurrency smoke tests.
- Integration-test guard that refuses to run against any database other than the test container.
- Apache License 2.0.
- Gradle multi-project build (Kotlin DSL, version catalog, wrapper 9.9.4) with a Java 21
  toolchain, Spotless formatting, and separate `test` and `integrationTest` suites.
- `ledger-service` Spring Boot 4.1.4 application with Spring JDBC, Flyway, validation and
  Actuator (`health` and `info` only).
- Docker Compose environment with PostgreSQL 18.7 bound to localhost on a configurable port, and
  an initialisation script creating the `ledgerline` database, the `ledgerline_owner` migration
  role and the least-privilege `ledgerline_app` runtime role.
- Flyway baseline migration `V1__baseline.sql` creating `ledger.schema_info`.
- Startup check that fails when the application datasource cannot connect or connects as a
  superuser.
- Integration tests against PostgreSQL 18 via Testcontainers covering server version, migration
  history, role identity and privileges, denied DDL and mutation, Actuator endpoints and startup
  failure modes.
- Documentation: product requirements, engineering invariants, system architecture, domain
  research, testing strategy, known limitations and architecture decision records 0001 to 0007.

### Changed

- The Gradle daemon runs on Java 21, pinned through the daemon JVM criteria.
- `/actuator/health` no longer shows components to anonymous callers.
- The runtime role can only read the Flyway schema history.

### Fixed

- The verifier no longer reports hold releases made through the API as idempotency keys without a
  transaction; release keys are checked against the hold they closed.
