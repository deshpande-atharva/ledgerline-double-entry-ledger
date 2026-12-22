# ADR-0008: Application-maintained materialized balances

- Status: Accepted
- Date: 2026-12-22

## Context

Balance reads (current posted, pending and available balance) must be fast and the no-negative
rule (INV-04) must be checked against a value that cannot change before commit. Summing all of an
account's entries on every read and every posting does not scale. A materialized row per account
(`account_balances`) solves both problems, but it must always equal the sum of the account's
entries (INV-03).

## Options

1. **Trigger-maintained balances**: an `AFTER INSERT` trigger on `entries` updates
   `account_balances`.
2. **Application-maintained balances**: the posting service locks the balance rows, computes new
   sums in the domain layer, and updates them in the same transaction as the entry inserts.
3. **No materialization**: compute balances from entries on demand.

## Decision

Option 2. `PostingService` locks the affected `account_balances` rows (`SELECT ... ORDER BY
account_id FOR UPDATE`), computes new sums and versions with `PostingRules.plan`, inserts the
transaction and entries, and updates each locked row with a condition on the version it locked.
The update and the inserts commit or roll back together. INV-03 is verified independently by the
`balanceDrift` query, which recomputes sums from entries.

The database still constrains the balance row itself: sums are non-negative and a check
constraint rejects a negative available balance on no-negative accounts, regardless of who writes
the row.

## Consequences

- The balance formulas and the no-negative rule exist once, in Java, where they are unit- and
  property-tested; the lock gives the check a stable value.
- One update per affected account per posting, instead of one per entry, when an account appears
  more than once in a transaction.
- A code path that inserts entries without updating balances would cause drift; this is detected,
  not prevented, by `balanceDrift`. Raw-SQL writes outside the application are not reconciled
  automatically.
- Trigger maintenance (option 1) would make drift impossible for inserts but would duplicate the
  formulas in PL/pgSQL, add per-row trigger cost to every entry, and still need the lock for the
  no-negative check.

## Revisit when

- Drift is observed in practice, or a second writer of entries appears.
- Benchmarks show the separate update statements dominate posting latency.
