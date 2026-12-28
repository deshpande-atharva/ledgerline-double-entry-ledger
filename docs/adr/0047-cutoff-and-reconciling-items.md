# ADR-0047: Cutoff and reconciling-item model

- Status: Accepted (direction); implementation pending
- Date: 2026-12-28

## Context

Each party keeps its own clock: the bank posts on value and booking dates, the processor makes
funds available and pays out on its schedule, the ledger books when Ledgerline commits, and an
application view lags its events. Raw equality between these views is the wrong invariant; the
views agree only at a defined cutoff and only after differences that are legitimately in flight
are named.

Today the bank cash check compares the statement's closing balance with the ledger's current bank
cash (no cutoff) plus the first statement's opening balance and the amounts of statement lines in
open breaks. Any book-side movement of bank cash that no statement shows yet, or will ever show,
becomes one `CASH_BALANCE_DIFFERENCE` break and a review item for "other movements"; nothing names
it, owns it or ages it. Feed controls exist only inside each file (trailer counts and totals,
opening plus lines equals closing, duplicate files by content hash); continuity across statements
and count and gross controls across sides are not checked.

## Options

1. **Keep the closing-balance comparison** and resolve differences by hand.
2. **Cutoff model with typed reconciling items**: compare views at one cutoff per party, and let
   only named, owned, aging items explain differences; anything unexplained is a break.
3. **Continuous matching without cutoffs**: match events as they arrive and never compare
   balances.

## Decision

Option 2.

- **Cutoff.** A proof is computed for a ledger, account and currency at a cutoff. Each side is
  read at its own cutoff: the statement's closing balance and period, the processor report's
  settlement date, and the ledger's balance as of effective time at the cutoff, as known when the
  proof runs. The proof records all of them.
- **Reconciling items.** A reconciling item has a type (timing, unposted on either side, fee
  netting, unknown processor outcome), an origin (the transaction, line or report row that created
  it), an expected clearing date, a maximum age and an owner. An item past its maximum age becomes
  a break. Items are records, never inferred at display time.
- **Breaks.** Only what no reconciling item explains is a break. Break kinds are aligned with a
  taxonomy: timing, unposted, fee netting, missing, duplicate, amount, bank error, book error and
  unknown outcome. Every break has an owner.
- **Beyond net zero.** Proofs compare item counts and gross debits and credits as well as net
  amounts, so offsetting errors do not cancel.
- **Feed completeness and continuity.** Opening plus lines equals closing per file (exists);
  sequence or count controls; duplicate files (exists, by content hash); statement-period
  continuity, where each statement's opening balance equals the previous closing balance with no
  gap or overlap in periods.
- **Views.** The bank statement, processor report, ledger and the event-built merchant activity
  projection are compared as separate views where they carry the same facts.

## Consequences

- The cash check is rewritten; the current comparison becomes one step of the proof.
- The correctness oracle fails on an unexplained cash residual, and a fault-free baseline must
  reconcile with zero breaks. The fault-injection workload posts book-side bank cash that no
  synthetic statement shows; that becomes either a modelled bank-side counterpart or a named
  reconciling item, not a silent difference.
- New tables for reconciling items and proofs, and migrations with upgrade fixtures.

## Revisit when

- A real bank or processor feed shows clocks or item types the model cannot express.
- Proof computation at volume is too slow to run daily.
