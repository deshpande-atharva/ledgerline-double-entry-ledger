# ADR-0005: Pessimistic ordered locking at Read Committed

- Status: Proposed. To be validated by concurrency tests and benchmarks before acceptance.
- Date: 2026-12-22

## Context

Concurrent postings may touch the same accounts, and some accounts are hot (for example, a
settlement clearing account involved in every card transaction). Postings must keep materialized
balances equal to the sum of entries (INV-03) and must never let a no-negative account go below
zero (INV-04). Deadlocks and retry storms must be avoided.

## Options

1. **Pessimistic ordered locking at Read Committed**: lock the balance rows of all accounts in a
   transaction with `SELECT ... FOR UPDATE`, always in ascending account id order, then validate
   and write.
2. **Serializable isolation with retry**: rely on PostgreSQL's serializable snapshot isolation and
   retry on serialization failures.
3. **Optimistic versioning**: read balance rows with a version, write with
   `UPDATE ... WHERE version = ?`, and retry on conflict.

## Decision (proposed)

Option 1. Each posting locks every affected balance row in a single deterministic order, which
rules out lock-order deadlocks between postings, and performs its balance check under the lock so
the check cannot be invalidated before commit. Read Committed is sufficient because every value
that the decision depends on is read under a row lock.

## Consequences

- Correctness does not depend on retries; contention shows up as waiting, not as failures.
- Hot accounts serialize all postings that touch them; throughput on a hot account is bounded by
  lock hold time. Mitigations (sub-accounts, deferred aggregation for hot accounts) may be needed.
- Any code path that locks balance rows in a different order risks deadlocks; this is enforced by
  routing all balance locking through one component.

## Validation plan

Concurrency tests against real PostgreSQL racing debits against a single no-negative account and
postings across overlapping account sets, followed by verifier checks. Benchmarks compare the three
options for throughput, p99 latency and retry or abort rates under low, medium and hot-account
contention. The results decide whether this record is accepted or superseded.

## Revisit when

- Benchmarks show Serializable with retry or optimistic versioning materially outperforms this
  approach under expected contention without loss of correctness.
- Hot-account contention exceeds latency budgets.
