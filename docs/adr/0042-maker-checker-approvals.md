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

## Amendment: every adjustment, with per-ledger thresholds

Protection first covered only adjustments of protected accounts; any other manual adjustment
(for example expense against suspense) could still be posted by one key. Now every manual
`ADJUSTMENT` needs an executed approval unless it touches no protected account and, in each
currency, its debit total is at most the ledger's adjustment threshold for that currency.

- Thresholds are an append-only history in `ledger.adjustment_thresholds` (ledger, currency,
  `adjustment_threshold_minor`, `effective_from`, reason, `set_by`); the latest row in effect
  applies, and with none recorded the threshold is 0, so every adjustment needs an approval.
- Raising a threshold relaxes a control, so it is admin-only and enforced by the database: only
  the owner role can insert a threshold, the runtime role can only read one, and rows are never
  updated or deleted. No API key, whatever its scopes, can change a threshold. An approval
  workflow for thresholds was considered and rejected: two colluding keys could then disable
  maker-checker for a ledger, which is what the control exists to prevent.
- The posting engine refuses an unapproved adjustment above the threshold
  (`422 ADJUSTMENT_REQUIRES_APPROVAL`); the same deferred trigger refuses it at commit (`LL170`),
  using the threshold in effect when the transaction was recorded.
- System postings (holds, captures, settlement, payouts, bank cash, FX, reversals) are other
  transaction kinds and are unaffected.
- Adjustments recorded before `approval_policy.all_adjustments_from` are grandfathered; the
  verifier checks those recorded since against the threshold then in effect.

## Amendment: manual matches of several subjects

A merged bank deposit (one line for several settlement batches) or a combined payout debit has a
many-to-one candidate but could not be matched manually, only resolved outside Ledgerline. A
`MANUAL_MATCH` may now name any stored candidate of at most the matching's maximum subjects
(`max-subjects`, 3) of one kind whose amounts sum exactly to the line.

- Options for bank cash: one posting per subject, or one per line. One per line was chosen: the
  bank moved one amount, the statement line is the evidence, and a bank reconciliation
  transaction stays linked to exactly one line with exactly its amount, so `check_bank_transaction`
  and the cash check keep their meaning.
- Every subject a matched line stands for is recorded in `bank_statement_line_subjects`, keyed by
  subject, for single and multi-subject lines alike (single ones by trigger when the line names its
  subject, existing ones backfilled). The key makes "each batch or payout matched at most once"
  hold across single and multi-subject lines, also under concurrent approvals: the second insert
  of a subject waits for the first transaction and then fails, and the approval fails with
  `MANUAL_MATCH_NOT_POSSIBLE`. Subjects are recorded in ascending id order so overlapping sets do
  not deadlock.
- `check_bank_transaction` checks that a matched line's subjects are of its kind, sum to the line,
  and are each a closed batch's net or a paid payout's amount.
- Only stored candidates can be matched: the approval stays bound to evidence the versioned rule
  set produced. A set an operator assembles is not accepted; such a break is resolved outside
  Ledgerline.

## Consequences

- Principals are API keys, not people. Two keys held by one person defeat the control; real
  four-eyes needs human identities and is future work.
- Write-offs and manual matches take two calls by two keys.

## Revisit when

- Human identities exist: bind approvals to people and roles, and forbid one person holding both.
