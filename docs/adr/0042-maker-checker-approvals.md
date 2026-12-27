# ADR-0042: Maker-checker approvals for protected adjustments, write-offs and manual matches

- Status: Accepted
- Date: 2026-12-26

## Context

An adjustment that moves bank cash, settlement clearing, payouts in transit or a merchant payable,
a write-off of a reconciliation break, and a manual match that posts bank cash are the actions
most able to hide a loss. One credential should not be able to perform them alone.

## Options

1. **Application check only**: a second call confirms the first. A bug or a direct insert
   bypasses it.
2. **Approval requests enforced by the database**: a request row with a strict state machine, a
   separation constraint, and deferred triggers that refuse the effect without an executed
   approval.

## Decision

Option 2.

- `approval_requests` (action `ADJUSTMENT`, `WRITE_OFF`, `MANUAL_MATCH`; status `PROPOSED`,
  `APPROVED`, `REJECTED`, `EXPIRED`, `EXECUTED`), append-only apart from its decision and
  execution columns, never deleted. `CHECK (decided_by <> requested_by)`. A row is never left
  `APPROVED` at commit: approval and execution happen in one transaction, after the request row
  lock and before the break, reconciliation and posting locks.
- Scope `ledger:approve` for approvers; requesters need `ledger:admin`.
- Execution re-checks everything: `ADJUSTMENT` posts the adjustment, `WRITE_OFF` also resolves
  the break `WRITTEN_OFF`, `MANUAL_MATCH` records the match and posts bank cash exactly as an
  automatic match would and resolves the break `MATCHED_MANUALLY`. Effects are attributed to the
  approver.
- Protection: the posting engine refuses an unapproved `ADJUSTMENT` touching a protected account
  (`422 ADJUSTMENT_REQUIRES_APPROVAL`); a deferred trigger refuses it at commit unless an executed
  approval names the transaction. Breaks resolved `WRITTEN_OFF` or `MATCHED_MANUALLY`, and lines
  matched manually, must reference their executed approval (deferred triggers).
- Requests expire after a configurable time to live (default 72 h) through a scheduled job.
- `ApprovalRequested` and `ApprovalDecided` events with outbox completeness.
- Protected adjustments and write-offs made before this change are grandfathered by a recorded
  policy start time, used by the verifier.

## Consequences

- Principals are API keys, not people. Two keys held by one person defeat the control; real
  four-eyes needs human identities and is future work.
- Write-offs and manual matches take two calls by two keys.

## Revisit when

- Human identities exist: bind approvals to people and roles, and forbid one person holding both.
