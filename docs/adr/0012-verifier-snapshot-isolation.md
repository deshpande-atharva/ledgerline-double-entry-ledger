# ADR-0012: Invariant verifier on a single REPEATABLE READ snapshot

- Status: Accepted
- Date: 2026-12-22

## Context

The verifier checks stored data against the ledger invariants (trial balance, materialized
balances equal entry totals, no-negative accounts, transaction balancing, idempotency key
references, attribution) while postings continue. A check that reads related data at different
moments can see a balance row from before a posting and entry totals from after it, and report a
violation that never existed. A verifier that cries wolf under normal load is worse than none.

## Options

1. **READ COMMITTED, one statement per check**: each statement sees its own snapshot.
2. **READ COMMITTED, each check written as a single SQL statement** that reads everything it
   compares.
3. **REPEATABLE READ, READ ONLY transaction around all checks**: every statement sees the
   snapshot taken at the transaction's first query.
4. **SERIALIZABLE, READ ONLY, DEFERRABLE**: a snapshot guaranteed free of serialization anomalies.

## Decision

Option 3. `VerificationService.run` executes all checks in one transaction configured with
`ISOLATION_REPEATABLE_READ` and `readOnly = true`, and records the isolation level reported by the
database (`repeatable read, read only`) on each run.

In PostgreSQL, REPEATABLE READ is snapshot isolation: all statements in the transaction see the
same committed state. Postings commit atomically (entries, transaction row, balance updates and
idempotency key together), so any snapshot contains either all or none of each posting, and every
invariant must hold in it. SERIALIZABLE would add no value for a read-only check of states that are
each produced by a single atomic commit, and `DEFERRABLE` can make the verifier wait.

The checks read balance rows and entry totals in separate statements and compare them in Java,
which keeps each query simple and lets one run report many kinds of violation; this design is only
correct because of the shared snapshot.

## Evidence

- `VerificationIT.verificationDuringConcurrentPostingsNeverReportsViolations`: eight threads post
  random transfers (1,200 commits) while verification runs back to back; 171 runs, zero
  violations.
- Mutation check: with the verifier switched to READ COMMITTED, that test failed in three out of
  three runs. Runs reported INV-03 violations whose balance row was one version behind its entry
  totals (for example, materialized version 38 against 39 entries): the balance rows were read
  before a posting committed and the entry totals after it.
- The earlier `BalanceService.balanceDrift` query, which runs at READ COMMITTED, computes drift in
  a single SQL statement. A temporary experiment ran it continuously for 30 seconds against eight
  posting threads, three times: 5,482, 5,392 and 5,580 runs, none reporting drift. A single
  statement already reads one snapshot even at READ COMMITTED, so the false positives suspected for
  it could not be reproduced. The multi-statement verifier is where the isolation level matters.

## Consequences

- Verification never blocks postings and postings never block verification (snapshot reads take
  no row locks).
- A long verification run holds back the `xmin` horizon for its duration, which delays vacuum on
  busy tables. Runs scan one ledger's entries; their duration on large ledgers has not been
  measured.
- Violations found are real at the snapshot's point in time, which makes them actionable.

## Statement timeout

Application connections default to a 30 s `statement_timeout` (ADR-0015), which a full scan of a
large ledger could exceed. The verifier's transaction starts with
`SET LOCAL statement_timeout` to `ledgerline.verification.statement-timeout` (default 5 minutes),
which applies to every check in the snapshot and reverts when the transaction ends, so other work
on the same pooled connection keeps the 30 s default. `DatabaseTimeoutsIT` shows `5min` inside the
verifier's transaction and `30s` after it.

## Revisit when

- Verification run time on large ledgers becomes long enough to matter for vacuum; incremental
  verification (checking only entries since the last verified version) would then be needed.
- A check needs data written by other systems outside the ledger's transactions.
