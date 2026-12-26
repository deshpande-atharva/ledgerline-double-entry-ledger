# ADR-0036: Read-only views for reads across modules

- Status: Accepted
- Date: 2026-12-26

## Context

Modules talk through Java interfaces, but some checks must run inside the database or inside one
SQL statement: a trigger that re-checks an invariant at commit, or a verifier query that compares
two modules' data on one snapshot. Until now such reads named the other module's tables directly
(the settlement reader, R-47, and verifier queries written before any rule existed). A module that
reads another's tables couples itself to their physical layout: renaming a column breaks a module
that does not own it.

## Decision

- A module never reads another module's tables. A read across modules in SQL goes through a
  read-only view owned by the source module: created by a migration, granted `SELECT` only to the
  runtime role (default privileges would also have granted `INSERT`, which a single-table view
  accepts, so it is revoked first), and documented with a comment naming its owner.
- `V27` publishes the first views: `transaction_entries_view`, `account_balances_view` (ledger),
  `merchants_view`, `merchant_payable_movements_view` (payments), `settled_items_view`,
  `business_calendars_view` and `calendar_holidays_view` (settlement). The payouts module reads
  other modules only through them, in Java queries and in its triggers.
- `TableOwnershipTest` assigns every table to one module and fails when a module's Java code
  names another module's table. Its allowlist holds the settlement reader accepted as R-47 and
  the verifier queries that predate the rule (`PaymentConsistencyQueries`,
  `SettlementConsistencyQueries`), and nothing else.

## Consequences

- A module can change its tables freely as long as it keeps its views.
- The test scans string literals in Java sources, so SQL built at run time from fragments could
  evade it; migrations (triggers) are not scanned and are reviewed instead.

## Revisit when

- R-47 is resolved: the settlement reader then moves to views and leaves the allowlist.
