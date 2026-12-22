# ADR-0001: Modular monolith

- Status: Accepted
- Date: 2026-12-22

## Context

Ledgerline covers posting, holds, accounting periods, ingestion, settlement, reconciliation,
verification, an API, security and audit. Most money-moving operations must change several of
these areas atomically: a capture updates a hold, posts entries, updates balances, records an
idempotency result and writes an outbound event. The system is built and operated by a very
small team.

## Options

1. **Microservices** per area, each with its own database, coordinated by events or sagas.
2. **Unstructured monolith**: one service with no enforced internal boundaries.
3. **Modular monolith**: one deployable and one database, with explicit modules whose boundaries
   are enforced by tests.

## Decision

Option 3. One Spring Boot service, `ledger-service`, organised into modules (`posting`, `holds`,
`periods`, `ingestion`, `outbox`, `settlement`, `reconciliation`, `verifier`, `api`, `security`,
`audit`). Modules interact through Java interfaces, not by reading each other's tables. Boundaries
are enforced with ArchUnit tests once domain code exists. The simulator and the UI are separate
deployables because they are not part of the system of record.

## Consequences

- Multi-area operations stay inside one local ACID transaction; no distributed transactions or
  compensating sagas are needed for core money movement.
- One process to deploy, observe and debug.
- Modules cannot be scaled or deployed independently. All modules share one database and its
  capacity.
- Boundary discipline depends on enforced tests; without them the codebase would drift toward an
  unstructured monolith.

## Revisit when

- One module's load or release cadence differs enough from the others to justify a separate
  deployable (for example, reconciliation batch jobs competing with posting latency).
- The team grows to the point where independent ownership of modules is blocked by a shared
  deployable.
