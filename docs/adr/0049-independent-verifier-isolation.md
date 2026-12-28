# ADR-0049: Independent verifier isolation

- Status: Accepted (direction); implementation pending
- Date: 2026-12-28

## Context

The existing invariant verifier runs inside `ledger-service`, reads the same database through the
same code base and checks it on a consistent snapshot. That catches drift and violations, but a
defect shared by the posting code and the verifier (a wrong query, a misread rule) can hide in
both. A proof that only Ledgerline can recompute is still an assertion.

## Options

1. **Keep the in-service verifier** as the only check.
2. **A separate verifier module** with no dependency on `ledger-service` that reads only a
   standardized export and its manifest.
3. **Third-party reconciliation software** reading the database.

## Decision

Option 2, alongside the in-service verifier, which stays.

- **Export.** One row per owner per custodial account and currency at a cutoff, with a manifest
  that carries control totals (sums by account and currency), the row count, the cutoff, the
  format version and a SHA-256 hash of the rows.
- **Verifier.** A separate Gradle subproject with no project or library dependency on
  `ledger-service` (enforced in the build and by a test), sharing no production code. It checks the
  manifest hash and counts, recomputes every total and the ownership proof from the rows alone,
  and reports each difference.
- **Recovery-from-export drill.** Owner balances are reconstructed from the latest export alone
  after the database is assumed lost, and compared with a restored database.

## Consequences

- The export format is a public contract with a version and a compatibility policy.
- Duplicated logic between the service and the verifier is intended; that duplication is what
  makes the check independent.
- The fault-injection oracle gains the ownership proof and the verifier's result.

## Revisit when

- The export becomes too large to verify in one pass (stream it in partitions with per-partition
  control totals).
