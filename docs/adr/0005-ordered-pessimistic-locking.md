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

## Lock order across holds, reversals and periods

Holds, reversals and periods add locks before the balance rows. Every operation takes them in
this order and never in reverse:

1. idempotency key claim;
2. reversal target (transaction-scoped advisory lock, reversals only);
3. period administration (advisory, opening and closing periods only), then the accounting
   period: gate (advisory) and row, shared and `FOR SHARE` for postings, exclusive and
   `FOR UPDATE` for close (ADR-0014);
4. hold row (`FOR UPDATE`; the expiry job uses `FOR UPDATE SKIP LOCKED`);
5. `account_balances` in ascending `account_id`, in one statement.

The period close reads entries but never locks balance rows; release and expiry take no period
lock. The reversal lock was added after a test showed that, of two concurrent reversals of one
transaction, the loser could fail with `INSUFFICIENT_AVAILABLE_BALANCE` (the winner had already
drawn the wallet down) instead of `TRANSACTION_ALREADY_REVERSED`; serialising reversals of one
target makes the loser see the committed reversal. The unique index on
`reverses_transaction_id` remains the backstop.

The concurrency study was rerun unchanged with these locks in place (single local run each,
observations, not benchmarks):

| Workload | Run | Committed | Rejected | Retries | Wall time | Postings/s | p50 / p95 / p99 |
|---|---|---|---|---|---|---|---|
| A: high contention | earlier | 16,000 | 0 | 0 | 100.4 s | 159.4 | 180.4 / 358.2 / 483.4 ms |
| A: high contention | rerun | 16,000 | 0 | 0 | 65.3 s | 245.0 | 121.0 / 206.6 / 263.8 ms |
| B: low contention | earlier | 16,000 | 0 | 0 | 58.7 s | 272.5 | 110.0 / 230.5 / 322.6 ms |
| B: low contention | rerun | 16,000 | 0 | 0 | 42.5 s | 376.9 | 80.9 / 149.9 / 205.0 ms |
| C: overdraft race | earlier | 14,211 | 1,789 | 0 | 94.4 s | 150.6 | 169.0 / 337.0 / 452.7 ms |
| C: overdraft race | rerun | 14,484 | 1,516 | 0 | 68.5 s | 211.3 | 128.8 / 205.6 / 256.7 ms |

Every rerun workload passed verification with zero violations and needed no retries. The rerun
was faster on the same machine although each posting now also takes a period lock; with one run
each, the difference is within what host load can explain and is not attributed to any change.
Workload C's rejections depend on the random interleaving of credits and debits.

## Validation plan

Concurrency tests against real PostgreSQL racing debits against a single no-negative account and
postings across overlapping account sets, followed by verifier checks. Benchmarks compare the three
options for throughput, p99 latency and retry or abort rates under low, medium and hot-account
contention. The results decide whether this record is accepted or superseded.

## Revisit when

- Benchmarks show Serializable with retry or optimistic versioning materially outperforms this
  approach under expected contention without loss of correctness.
- Hot-account contention exceeds latency budgets.
