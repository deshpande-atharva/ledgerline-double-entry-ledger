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

## Implementation

- `AccountBalanceRepository.LOCK_FOR_UPDATE` locks all balance rows of a posting in one statement:
  `SELECT ... FROM ledger.account_balances WHERE account_id IN (...) ORDER BY account_id FOR UPDATE`.
  PostgreSQL locks rows as the sorted result is produced, so every posting acquires its locks in
  ascending account id order.
- `PostingService.post` runs at `READ COMMITTED` (stated explicitly). The no-negative check and
  the new sums are computed from the locked rows, and each balance update is conditional on the
  locked version.
- The ordering must come from the query. A mutation test that removed `ORDER BY account_id`
  produced `deadlock detected` errors even for postings that always list the same two accounts in
  the same order: without `ORDER BY`, rows are returned (and locked) in scan order, which changes
  as row versions move.
- A concurrency smoke test (16 threads, 3,200 postings over five shared accounts, half listing
  the accounts in reverse order) completed with no failures, no new deadlocks in
  `pg_stat_database`, zero trial balance and no drift. This is evidence of correctness, not of
  performance; the comparison with the alternatives below is still outstanding.

## Concurrency study (correctness under load)

`ConcurrencyStudyIT`, run with `./gradlew :ledger-service:concurrencyStudy`, submits postings
through the full path (idempotency key claim, ordered lock, no-negative check, bounded retry for
SQLSTATE 40P01, 40001 and 55P03) from 32 threads, 500 postings each (16,000 per workload), against
one PostgreSQL 18.7 container, with a Hikari pool of 10 connections. One fifth of the postings
have four lines over three or four accounts, and half list their lines in reverse order, so
concurrent postings routinely name the same accounts in opposite orders.

| Workload | Accounts | Committed | Rejected | Retries (40P01 / 40001 / 55P03) | Verifier |
|---|---|---|---|---|---|
| A: high contention | 10 | 16,000 | 0 | 0 / 0 / 0 | passed, 0 violations |
| B: low contention | 1,000 | 16,000 | 0 | 0 / 0 / 0 | passed, 0 violations |
| C: overdraft race | 5 no-negative wallets plus 2 | 14,211 | 1,789 (insufficient available balance) | 0 / 0 / 0 | passed, 0 violations |

In every workload the transaction count equalled the committed postings, the entry count equalled
the committed lines, and the trial balance was zero. In workload C every wallet ended with a
non-negative available balance equal to the sum of its posted entries.

No posting needed a retry: ordered locking produced no deadlocks and no lock timeouts under these
workloads. The retry path is exercised by dedicated tests that provoke 55P03 (a balance row held
by another session past `lock_timeout`) and 40P01 (a raw-SQL session that locks in descending
order, which the application never does).

Throughput and latency from that single local run (Windows 11, Docker Desktop) were recorded as
observations, not benchmarks: workload A committed about 159 postings per second, B about 273 and C
about 151, with p99 latencies of roughly 0.3 to 0.5 s that include waiting for one of the 10 pooled
connections. They are not a basis for comparison with the alternatives.

Status remains Proposed: correctness is established, but the comparison with Serializable with
retry and optimistic versioning has not been run.

## Validation plan

Concurrency tests against real PostgreSQL racing debits against a single no-negative account and
postings across overlapping account sets, followed by verifier checks. Benchmarks compare the three
options for throughput, p99 latency and retry or abort rates under low, medium and hot-account
contention. The results decide whether this record is accepted or superseded.

## Revisit when

- Benchmarks show Serializable with retry or optimistic versioning materially outperforms this
  approach under expected contention without loss of correctness.
- Hot-account contention exceeds latency budgets.
