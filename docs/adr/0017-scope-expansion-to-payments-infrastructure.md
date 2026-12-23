# ADR-0017: Scope expansion to payments infrastructure

- Status: Accepted
- Date: 2026-12-23

## Context

Ledgerline began as a double-entry ledger with settlement and reconciliation for a payments
platform. The ledger core is in place: database-enforced double entry, immutability, holds,
reversals, accounting periods, FX conversion, idempotent operations, API-key security and a
snapshot verifier. Money still enters the ledger only through direct API postings; nothing models
the payments that cause those postings, the processors that confirm them, or what happens when a
processor's answer is lost.

The project owner has approved extending the scope from a ledger to the financial infrastructure
of a payments business: payment orchestration over simulated processors, an event backbone,
settlement and payouts, reconciliation, merchant webhooks, an operations console and a cloud
deployment. The ledger remains the system of record; every new capability moves money only
through it.

## Options

1. **Keep the original scope.** Finish settlement and reconciliation over directly posted
   transactions. Smaller, but leaves the hardest correctness problem of a payments system,
   uncertain outcomes from external processors, out of scope.
2. **Expand to payments infrastructure, in milestones.** Add payment orchestration first, then
   events, settlement, reconciliation and operations, each built on the ledger and reviewed
   before the next.
3. **Expand broadly at once.** Start several of these areas in parallel.

## Decision

Option 2. The remaining work is planned as milestones; each phase is implemented and reviewed on
its own:

| Milestone | Phases |
|---|---|
| M1 Payment orchestration | P4 payment orchestration core (merchants, processors, payment intents and attempts, a processor simulator, uncertain-outcome handling, routing with a circuit breaker, fees at capture, balance rebuild); P4B refunds, processor callbacks, authorization expiry |
| M2 Events, settlement, reconciliation | P5 event backbone (transactional outbox and inbox, Avro with a schema registry, a real broker, signed merchant webhooks as the first consumer, dead-letter handling, replay, projection rebuild); P6 settlement, fees and payouts (Spring Batch, settlement calendar); P7 file ingestion and reconciliation (camt.053 subset, matching, exception queue, maker-checker) |
| M3 Hardening | P8 failure injection; P9 performance; P10 readiness audit |
| M4 Merchant platform | P11 merchant platform and treasury |
| M5 Operations | P12 operations console |
| M6 Cloud | P13 observability; P14 Azure deployment with Terraform and CI/CD |
| M7 Assistant | P15 optional read-only assistant |
| M8 Completion | P16 final audit and documentation |

Non-goals and deferrals, each to be revisited only with evidence:

- **Kafka Streams**: not used; consumers are plain consumers with an inbox.
- **Redis**: not part of the architecture; if ever added, only for API rate limiting.
- **Client SDKs**: not built; the OpenAPI document is the contract.
- **Liquidity projections**: deferred.
- **Real sandbox processors**: not integrated; processors are simulated.
- **Table partitioning**: deferred until measurements show it is needed.
- **Multiple partial captures** of one authorization: a non-goal; one capture per authorization.
- **AI features**: deferred to the optional, read-only P15; nothing in the money path depends on
  them.

The existing non-goals stand: no connectivity to real banks or card networks, no compliance
claims, no multi-region deployment or sharding.

## Consequences

- The ledger keeps its invariants and its place as the only writer of money. New modules post
  through the ledger's application services and never write ledger tables directly.
- Requirements FR-20 onwards are added as planned and become implemented phase by phase.
- Scope growth is a project risk in its own right: each phase states an execution boundary, and
  work outside it is not started.
- Processor timeouts make outcomes ambiguous; the payment design must treat "unknown" as a state,
  never as success or failure.
- Running a broker, Spring Batch on Spring Boot 4 and a cloud deployment add dependencies whose
  maturity must be verified when their phases start.

## Revisit triggers

- A milestone cannot keep the ledger's invariants without weakening them.
- A planned dependency (broker, schema registry, Spring Batch, cloud services) is unavailable or
  incompatible with the pinned stack when its phase starts.
- Cloud cost or operational effort exceeds what a portfolio deployment can justify.
