# Product Requirements

## Purpose

Ledgerline is the system of record for money movement in a payments platform with two product
lines:

- **Card acquiring**: the platform accepts card payments on behalf of merchants. A processor
  authorizes and captures transactions and later pays the platform out, net of fees, with a
  payout report.
- **Stored-value wallet**: customers hold balances on the platform. Spending can be authorized
  first (a hold that reduces the available balance) and captured or released later.

The ledger records every movement as balanced double-entry transactions, derives balances from
those entries, settles at end of day, and reconciles its view against external reports so that
every difference is explained.

### Direction: proof over asserted state

The product direction is proof over asserted state. At an explicit daily cutoff, Ledgerline is to
show that the balances of the beneficial owners of pooled funds, plus reconciling items that are
named, owned and aging, equal the control balances of the bank and the processor; every other
difference is a typed break; and an independent party can rebuild every owner's balance from a
standardized export and its control totals.

This direction is planned, not built. Its requirements are FR-40 to FR-50 under
[Planned requirements](#planned-requirements), each with its status and target phase
([ADR-0046](adr/0046-proof-over-asserted-state.md)). What is
built today (FR-01 to FR-39 where marked implemented) is the ledger, settlement, payouts and
reconciliation that such a proof stands on. Payment orchestration (FR-20 to FR-28) is built and
is supporting functionality: it creates the money movements a proof has to account for.

## Scope classes

| Class | Meaning |
|---|---|
| **Core** | Required for the system to be a credible ledger. Built first, tested most deeply. |
| **Extended** | Makes the system useful for operations; built on top of a stable core. |
| **Supporting** | Tooling that demonstrates and validates the system (simulator, UI). |

## Functional requirements

| ID | Requirement | Class |
|---|---|---|
| FR-01 | Ledgers and accounts with an account type, normal balance (debit or credit), ISO 4217 currency and an optional no-negative constraint; a seeded chart of accounts. | Core |
| FR-02 | Post balanced multi-entry transactions: entries balance per currency, each entry's currency equals its account's currency, amounts are integer minor units. | Core |
| FR-03 | Posted, pending and available balances: current, as of a given account version, and as of a given effective date. | Core |
| FR-04 | Every endpoint that creates a financial effect or is retried by an external client requires an idempotency key: transaction posting (including adjustments), reversal, hold authorization, capture and release, and FX conversion. Administrative writes that have no financial effect (ledger, account and period creation, period close, verification runs) do not; account creation is protected by its natural key, the account code. | Core |
| FR-05 | Holds: authorize (reserving funds as pending entries that reduce the source's available balance), capture once for up to the authorized amount (posting a separate transaction at capture time and releasing any remainder), release, and expire automatically after an expiry time of at most a configured maximum. Every hold ends in exactly one terminal state. Multiple partial captures per hold are a non-goal. | Core |
| FR-06 | Reversals and adjustments recorded as new transactions linked to the original. A reversal mirrors every posted entry of its target, is effective no earlier than the target, and is allowed at most once per transaction and never for a reversal. An adjustment carries a mandatory reason and may reference the transaction it corrects. Maker-checker approval of manual adjustments is part of FR-15. | Core |
| FR-07 | Value dating and accounting periods with close. Periods are half-open UTC intervals per ledger that never overlap; every new transaction must be effective inside an open period and not more than a configured tolerance in the future. Periods close in order, only after they end; closing records each account's cumulative posted sums and blocks further postings into the period. | Core |
| FR-08 | Multi-currency support through FX conversion between two accounts of different currencies in one ledger, at a rate supplied by the caller (target units per one source unit, a positive decimal with at most 12 fractional digits) together with its source and quote reference. The conversion debits the source account and credits the source-currency FX position account, and debits the target-currency FX position account and credits the target account, so each currency balances on its own. The target amount is the exact product rounded HALF_EVEN to a whole minor unit; the rate, unrounded result, rounding mode and residual are recorded with the conversion. FX position accounts are identified by a system role, one per ledger and currency. Conversion is idempotent and reversible through the ordinary reversal. Rate feeds, revaluation and FX profit and loss are non-goals for now. | Extended |
| FR-09 | Idempotent, reorder-tolerant consumption of processor events. Processor events arrive as signed HTTP callbacks through a durable inbox (FR-27); the idempotent, reorder-tolerant consumer framework for Kafka events is FR-29. | Extended |
| FR-10 | Transactional outbox publishing posted-transaction and settlement events. Posted-transaction, payment, refund, FX, period-close (FR-29) and settlement-batch (FR-31) events are published. | Extended |
| FR-11 | End-of-day settlement batches with cutoffs and expected-settlement items. Refined by FR-31. | Extended |
| FR-12 | Ingestion of processor payout CSV files and camt.053-subset bank statements, with validation. | Extended |
| FR-13 | Deterministic multi-pass reconciliation that records the matching rule and the evidence for every match. | Extended |
| FR-14 | Break classification (missing in ledger, missing in statement, duplicate, amount mismatch, timing, currency mismatch) and a break lifecycle. | Extended |
| FR-15 | Break resolution by adjustment, late match or write-off; maker-checker approval for manual adjustments. | Extended |
| FR-16 | Invariant verifier: trial balance, balance drift and constraint violations. | Core |
| FR-17 | Deterministic synthetic simulator that produces events and files with seeded breaks and ground-truth labels. | Supporting |
| FR-18 | Scoped API authentication and an audit trail. | Core |
| FR-19 | Breaks-investigation UI. | Supporting |

### Planned requirements

Added by the scope expansion to payments infrastructure ([ADR-0017](adr/0017-scope-expansion-to-payments-infrastructure.md)).
Each becomes implemented in its phase; none is built yet unless its status says so.

| ID | Requirement | Phase | Status |
|---|---|---|---|
| FR-20 | Merchants (a payable account, a fee schedule of basis points plus a fixed amount, a currency) and processors (code, base URL, receivable account, priority, enabled flag), configured through admin endpoints. | P4 | Implemented |
| FR-21 | Payment intents for CARD (through a processor) and WALLET (through ledger holds) with authorize, capture (once, partial allowed) and cancel, automatic or manual capture, and a full attempt and event history. | P4 | Implemented |
| FR-22 | Uncertain processor outcomes: a timeout or ambiguous failure leaves the payment in an UNKNOWN state, resolved by status inquiry or a retry with the same processor idempotency key, never by another processor; operations interrupted by a crash are recovered. Ledger money moves only on confirmed outcomes. | P4 | Implemented |
| FR-23 | Processor routing by priority with a circuit breaker per processor; a payment whose processor is set never changes processor. | P4 | Implemented |
| FR-24 | Fees computed at capture from the merchant's schedule and posted with the capture. | P4 | Implemented |
| FR-25 | Rebuild of materialized balances from the journal: verify by default, repair only on explicit request, audited. | P4 | Implemented |
| FR-26 | Refunds of captured payments, full or partial, several per payment: card refunds through the payment's processor with the same uncertain-outcome handling as captures, wallet refunds credited to the wallet; refunds in progress reserve their amount so the total never exceeds the captured amount; fees are not refunded. | P4B | Implemented |
| FR-27 | Processor callbacks (asynchronous outcome notifications), signed per processor, stored in a durable inbox before acknowledgement, deduplicated, tolerant of reordering, never overriding a recorded definite outcome (contradictions kept for review). | P4B | Implemented |
| FR-28 | Expiry of uncaptured authorizations: card authorizations after a configurable processor validity window, with no ledger effect; wallet authorizations with the hold the payment owns; captures at or after the expiry refused. | P4B | Implemented |
| FR-29 | Event backbone: every posted transaction, payment and refund transition, FX conversion and period close writes an event to a transactional outbox in the same transaction, with completeness enforced by the database; a single-leader relay publishes to Kafka in per-aggregate order with Avro schemas in a schema registry (FULL_TRANSITIVE compatibility checked in the build); consumers apply each event at most once through an inbox in the effect's transaction, park out-of-order events, and send failing records to a dead-letter topic with an admin replay; a merchant activity projection is rebuildable from the topic and checked against the payment tables. Refines FR-09 and FR-10. | P5 | Implemented |
| FR-30 | Signed merchant webhooks as the first external event consumer: per-merchant endpoints subscribed to public payment and refund event types, signing secrets returned once, stored encrypted and rotatable with an overlap; one durable delivery per endpoint and event, also when the topic is replayed; HMAC-SHA256 signatures over a timestamp and the exact body; at-least-once delivery outside database transactions with exponential retries, a final failed state, automatic disabling of gone or persistently failing endpoints, manual redelivery and test pings; delivery history; URLs restricted to public addresses checked at registration and at send time, without redirects; a versioned public payload contract with JSON Schemas, separate from the internal events. | P5B | Implemented |
| FR-31 | Settlement and processor fees as restartable batch jobs over a settlement calendar: business calendars with a time zone and holidays; settlement terms per processor integration and currency (calendar, cutoff local time, lag in business days); a processor fee schedule per integration and currency (basis points rounded HALF_EVEN plus a fixed amount, capped at the item's gross; refunds charged or not by policy). Each captured or refunded card item is assigned to exactly one batch per processor, currency and settlement date, late items to the next open batch; closing a batch posts one SETTLEMENT transaction (processor receivable to settlement clearing and processor fee expense, for either sign of the net) and publishes SettlementBatchClosed. Jobs are launched by a scheduler after each cutoff, or by an administrator, and restarted after failures; concurrent launches of one batch are refused. The processor simulator produces its own settlement report with seeded discrepancies and ground-truth labels. Bank cash is not posted (reconciliation). Refines FR-11. | P6 | Implemented |
| FR-38 | Merchant payouts as restartable batch jobs: payout settings per merchant and currency (DAILY or WEEKLY schedule on a business calendar, lag to arrival, minimum payout, a synthetic destination token and last four digits, never bank account numbers, payouts enabled flag, wallet hold in business days). Each card capture, wallet capture, wallet fee and refund that moved the merchant payable is a payable item with its signed amount: card items once their settlement batch is closed, wallet items after the hold. On each payout date the eligible items in no active payout become one payout when they sum to more than zero and at least the minimum and the payable can fund it; otherwise they carry forward. A source transaction is in at most one active payout (database-enforced). Creating a payout posts PAYOUT (merchant payable to payouts in transit); cancel before submission and bank return post PAYOUT_REVERSAL and release the items; paid posts nothing (bank cash waits for reconciliation). A deterministic synthetic instruction file per ledger, currency and date submits the payouts; the processor simulator answers it with a status file with seeded outcomes and ground-truth labels. Payout events with outbox completeness and `payout.*` merchant webhooks. Status-file ingestion is FR-32. | P6B | Implemented |
| FR-32 | File ingestion and reconciliation, refining FR-12 to FR-15. Settlement reports, payout status files and bank statements (synthetic formats; camt.053 only mapped) are registered once by SHA-256 through an upload API or a directory poller, validated whole (a failure rejects the file and stages nothing), staged as immutable lines and processed by restartable jobs. Settlement report rows are matched to settlement items by the processor idempotency key and classified (matched, unexpected, duplicate, amount, fee, currency, timing; missing after one business day; timing resolved automatically). Payout status lines drive payout outcomes; anomalies are breaks that change nothing. Bank statement lines are matched to batch deposits, paid payouts and fee rules; only matched lines post bank cash, and a closing balance that disagrees with bank cash is a high-severity break. Breaks are kept in a register with a lifecycle, resolutions (automatic timing, matched later, written off through a bank cash adjustment, external fix, false positive), events and metrics. A ledger can require a matched deposit before paying card items. Maker-checker approval is FR-39. | P7 | Implemented |
| FR-39 | camt.053 ingestion, degraded-reference matching and maker-checker, refining FR-12, FR-13 and FR-15. Bank statements are also accepted as a documented subset of ISO 20022 camt.053.001.08, parsed with a hardened streaming reader and validated against Ledgerline's own subset schema (no conformance claim). Lines whose reference leads nowhere are matched by amount, date window and what the reference still reveals, automatically only under mutual uniqueness; otherwise they are ambiguous breaks with stored candidates, and many-to-one candidates are searched for merged deposits. Every reconciliation row records its rule set version. Protected adjustments (bank cash, settlement clearing, payouts in transit, merchant payables), write-offs and manual matches take effect only when a second API key approves them; the database enforces separation and protection. | P7B | Implemented |
| FR-40 | Cutoff model: a reconciliation proof is computed per ledger, account and currency at an explicit cutoff; each side is read at its own cutoff (bank statement closing balance and period, processor report settlement date, ledger balance as of effective time at the cutoff as known when the proof runs), and the proof records all of them ([ADR-0047](adr/0047-cutoff-and-reconciling-items.md)). | P8B | Planned |
| FR-41 | Reconciling items: every difference that is legitimately in flight is a recorded item with a type (timing, unposted on either side, fee netting, unknown processor outcome), an origin, an expected clearing date, a maximum age and an owner; an item past its maximum age becomes a break. Only what no item explains is a break. | P8B | Planned |
| FR-42 | Feed completeness and continuity: opening balance plus lines equals closing balance for every statement format (exists per file); sequence or count controls per feed; duplicate files refused (exists by content hash); statement-period continuity (each opening balance equals the previous closing balance, with no gap or overlap of periods). Reconciliation also compares item counts and gross debits and credits across sides, not only net amounts. | P8B | Planned |
| FR-43 | Break taxonomy alignment: break kinds map to timing, unposted, fee netting, missing, duplicate, amount, bank error, book error and unknown outcome; every break has an owner. | P8B | Planned |
| FR-44 | Three- and four-way views: the bank statement, the processor report, the ledger and the event-built merchant activity projection are compared as separate views where they carry the same facts. | P8B | Planned |
| FR-45 | Beneficial owners and custodial accounts: custodial bank accounts linked to the ledger bank cash they are reconciled against; beneficial owners with ledger accounts holding their claims; titling evidence (title as recorded by the bank, agency indication, source document) stored as versioned facts with valid and recording time, never as a boolean that proves ownership; platform-owned funds in separate accounts ([ADR-0048](adr/0048-beneficial-ownership-and-titling-evidence.md)). | P8C | Planned |
| FR-46 | Daily ownership proof: per custodial account and currency at the cutoff, owner balances plus platform-owned funds plus reconciling items equal the bank control balance; residuals are named, aged items or typed breaks. | P8C | Planned |
| FR-47 | Standardized export: one row per owner per custodial account and currency at a cutoff, with a manifest carrying control totals, the row count, the cutoff, the format version and a SHA-256 hash of the rows. | P8C | Planned |
| FR-48 | Independent verifier: a separate module with no dependency on `ledger-service` and no shared production code that verifies the manifest and recomputes every owner balance and the ownership proof from the export alone; a recovery-from-export drill reconstructs owner balances after an assumed database loss ([ADR-0049](adr/0049-independent-verifier-isolation.md)). | P8C | Planned |
| FR-49 | Bitemporal as-of queries: balances and proofs as of valid (effective) time T as known at recording time K, reproducible for the same T and K. | P8C | Planned |
| FR-50 | ACH: a return, reversal and reinitiation state machine on banking-day clocks, ACH-debit funding, and provisional and final balances. Terminology keeps returns and reversals distinct; no Nacha conformance is claimed. | P11 | Planned |
| FR-33 | Merchant platform and treasury operations. | P11 | Planned |
| FR-34 | Operations console. Refines FR-19. | P12 | Planned |
| FR-35 | Observability: dashboards, alerts and tracing for the money path. | P13 | Planned |
| FR-36 | Cloud deployment on Azure with Terraform and CI/CD. | P14 | Planned |
| FR-37 | Optional read-only assistant over operational data; never in the money path. | P15 | Planned |

## Non-functional requirements

| ID | Requirement |
|---|---|
| NFR-01 Correctness | Engineering invariants INV-01 to INV-15 ([ENGINEERING_INVARIANTS.md](ENGINEERING_INVARIANTS.md)) hold under concurrency, retries, crashes and reordering. Where practical an invariant is enforced in the database as well as in application code. |
| NFR-02 Durability | A transaction acknowledged to a caller is committed in PostgreSQL. No acknowledged effect exists only in memory or in a message broker. |
| NFR-03 Auditability | Every state change is attributable to an authenticated principal and a time; corrections never erase history. |
| NFR-04 Determinism | Reconciliation and the simulator produce identical results for identical inputs, seed and rule version. |
| NFR-05 Concurrency | Concurrent postings against the same account serialize correctly and never violate no-negative constraints. Throughput targets and latency budgets are set from measured benchmarks, not assumed. |
| NFR-06 Least privilege | The runtime database role cannot change the schema and cannot update or delete journal entries. Credentials are never committed. |
| NFR-07 Testability | Correctness-critical behaviour is tested against real PostgreSQL (and later real Kafka), never an in-memory substitute. |
| NFR-08 Operability | Health and build information are exposed; failures to reach dependencies are visible at startup and through health checks. |
| NFR-09 Reproducibility | A clean checkout builds and passes its tests with the Gradle wrapper and Docker, with pinned dependency and image versions. |

## Non-goals

- Connectivity to real banks or card networks.
- Claims of PCI DSS, GAAP, IFRS or any regulatory compliance.
- Full ISO 20022 conformance; only a documented camt.053 subset is parsed.
- ERP, accounts payable and receivable.
- KYC, AML or fraud screening.
- Multi-region deployment, database sharding, Kubernetes.
