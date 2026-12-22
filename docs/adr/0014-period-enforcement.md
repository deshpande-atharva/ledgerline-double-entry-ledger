# ADR-0014: Accounting period enforcement and race-free close

- Status: Accepted
- Date: 2026-12-22

## Context

INV-12 requires that no entry is effective inside a closed period. Closing a period also records
each account's cumulative posted sums at the period end, which must equal the entries. Postings
and closes run concurrently at Read Committed, from several application instances and possibly
from raw SQL.

## Options

1. **Application check only**: read the period before posting. A close can commit between the
   read and the posting's commit.
2. **Serializable transactions** for posting and closing, relying on serialization failures.
   Postings already run at Read Committed with ordered locking (ADR-0005); switching them would
   add aborts on every conflict.
3. **Row locks on the period**: every new transaction locks the covering period row `FOR SHARE`
   in a trigger; closing locks it `FOR UPDATE`.
4. Option 3 **plus a fair gate**: an advisory lock per period taken before the row lock, shared by
   postings and exclusive for close.

## Decision

Option 4.

- `ledger_transactions_require_open_period` (`BEFORE INSERT` on `ledger_transactions`) finds the
  covering period (`LL070` if none), takes `lock_period_gate(id, false)`, reads the row
  `FOR SHARE` and requires `OPEN` (`LL071`). It applies to every insert, including raw SQL as the
  owner role. The application checks the same thing first, in the same order, for a clean error.
- `PeriodService.close` takes the ledger's period administration lock, then
  `lock_period_gate(id, true)`, then the row `FOR UPDATE`; it sets `CLOSED` with
  `closed_at = clock_timestamp()` and writes `period_closing_balances` from the entries effective
  before `ends_at`, in one transaction. It never locks balance rows.

Why this is race-free at Read Committed: `FOR UPDATE` conflicts with `FOR SHARE`, so the close
waits until every posting already holding the period's share lock has committed or rolled back.
Its closing-balance query runs after that wait, in a statement whose snapshot includes those
commits, and `closed_at` is taken after the lock, so every committed posting in the period has a
`created_at` before it. A posting that requests the share lock while the close holds the row lock
waits; when the close commits, PostgreSQL re-checks the latest row version and the trigger reads
`CLOSED`.

Why the gate: with row locks alone the test racing a close against a sustained stream of postings
showed the close starved. New `FOR SHARE` requests were granted while the close's `FOR UPDATE`
waited, because share lockers on a row do not queue behind a waiting exclusive request. The close
waited about 2.1 s while about 450 more postings entered the period, and under a longer stream it
would fail at the 5 s `lock_timeout`. Heavyweight advisory locks are granted in queue order: once
the close waits for the exclusive gate, later postings queue behind it. With the gate the close
took 54 to 68 ms in three runs and admitted at most 8 postings that were already in flight.

Other rules:

- Periods are half-open `[starts_at, ends_at)` in UTC, non-overlapping per ledger
  (`EXCLUDE USING gist` with `btree_gist`, a trusted extension created by the database owner).
- Periods close in order (`LL073`), only after they end (`PERIOD_NOT_ENDED`, application), and
  never reopen (`LL072`). No period may be opened before a closed one (`LL074`). Opening and
  closing are serialised per ledger by `lock_period_administration`.
- Discarding pending entries (hold capture, release, expiry) writes no transaction and takes no
  period lock, so it is allowed after the authorization's period has closed (ADR-0013).
- Reversals and adjustments are new transactions and need an open period like any other.

## Evidence

- `LedgerLifecycleConcurrencyIT.periodCloseRacingPostingsAdmitsNothingAfterTheClose`: no posted
  transaction in the period was created after `closed_at`, closing balances equal the final entry
  sums.
- `closeWaitsForAnUncommittedPostingThatBypassedTheApplication`: a raw-SQL posting holding the
  trigger's locks blocks the close until it commits, and is included in the closing balances.
- Mutation checks: removing only the trigger's `FOR SHARE` (gate kept) was not caught, because the
  shared gate alone conflicts with the exclusive gate; removing both gate and `FOR SHARE` from the
  trigger was caught by the raw-SQL test; removing all period locking was caught by the race test
  (closing balances short by 1 to 2 postings, three of three runs).

### Verifier limitation

The verifier's "posted after close" check compares a transaction's `created_at` with the period's
`closed_at`. `created_at` defaults to `now()`, which in PostgreSQL is the start time of the
writing transaction, not its commit time. A posting whose transaction started before the close
began, but which somehow committed after it, would carry a `created_at` earlier than `closed_at`
and pass this check. The check therefore only detects postings that started after the close. The
primary detector is the closing-balance check, which recomputes each closed period's balances from
the entries and compares them with the stored closing balances: any posting admitted into the
period after its balances were recorded makes them differ. The mutation that removed all period
locking was caught by that comparison, not by the `created_at` check. No schema change is made;
recording commit time would need a commit timestamp that PostgreSQL does not expose per row
without `track_commit_timestamp`.

## Consequences

- Every new transaction takes one advisory lock and one row lock on its period; all postings in
  a period share them, so they do not contend with each other, only with close.
- A close briefly blocks new postings into that period (tens of milliseconds observed).
- Advisory lock keys are 64-bit hashes of the period id; a collision would only serialise two
  unrelated periods' closes with each other's postings, never admit a wrong posting.

## Revisit when

- Ledgers need reporting time zones or non-monthly periods.
- Close must run on very large ledgers, where computing closing balances while postings into the
  period wait becomes too slow; closing balances could then be computed from snapshots.
