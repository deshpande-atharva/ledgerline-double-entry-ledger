# ADR-0013: Hold capture as a separate posted transaction

- Status: Accepted
- Date: 2026-12-22

## Context

A hold reserves funds on a source account for a later capture. It is written as a `PENDING`
`HOLD_AUTHORIZATION` transaction whose pending entries reduce the source's available balance
without changing its posted balance. When the hold is captured, money must move in posted
history; when it is released or expires, the reservation must disappear.

Entries carry the effective time of their transaction, which never changes (`ledger_transactions`
is immutable except for its status, and entries match their transaction's `effective_at`).
Period close, as-of-effective balances and later reconciliation all read posted entries by
effective time.

## Options

1. **Capture in place**: move the authorization `PENDING -> POSTED`, flipping its entries to
   `POSTED`. A partial capture would need the entry amounts changed, or extra entries added to a
   transaction that is already balanced.
2. **Capture as a new transaction**: archive the authorization (`PENDING -> ARCHIVED`, entries
   `PENDING -> DISCARDED`) and post a new `HOLD_CAPTURE` transaction, effective at capture time,
   for the captured amount, in the same database transaction.

## Decision

Option 2.

- In-place capture would value-date captured money at authorization time. An authorization in a
  period that has since closed would, on capture, add posted entries inside the closed period and
  invalidate its closing balances, breaking INV-12.
- Partial capture would require changing entry amounts, which INV-02 forbids.
- With a new transaction, posted history only ever grows forward: the capture is effective now, in
  an open period, and is checked by the same posting rules (balancing, currency, no-negative,
  period) as any other posting.

`HoldService.capture` locks the hold row, requires `AUTHORIZED` and not expired, archives the
authorization through `archive_hold_authorization`, posts the `HOLD_CAPTURE` transaction for the
captured amount from source to destination, and marks the hold `CAPTURED` with the capture
transaction id, all in one database transaction. Release and expiry archive without posting.

Discarding pending entries is allowed even when the authorization's period is closed: it changes
no posted entry, so closing balances (posted sums only) stay correct. The deferred trigger
`holds_consistent_with_transactions` checks at commit that a terminal hold's authorization is
`ARCHIVED` with every entry `DISCARDED`, and that a captured hold's capture transaction is
`POSTED`, of kind `HOLD_CAPTURE`, and moves exactly the captured amount from source to destination.

## Consequences

- One capture per hold. The uncaptured remainder is released by the capture; multiple partial
  captures are a non-goal for now.
- The authorization and the capture are two transactions; reports that follow a hold use
  `holds.authorization_transaction_id` and `holds.capture_transaction_id`.
- The runtime role still has no `UPDATE` on entries or transactions; archiving goes through a
  `SECURITY DEFINER` function restricted to pending hold authorizations.
- Capture can fail where the authorization succeeded, for example if the capture time falls in no
  open period. The hold then stays `AUTHORIZED`.

## Revisit when

- Multiple partial captures against one authorization are required (card incremental or split
  shipments); the hold would then track a captured total and each capture would release nothing
  until the last.
