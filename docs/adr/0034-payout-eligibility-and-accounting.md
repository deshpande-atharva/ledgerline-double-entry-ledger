# ADR-0034: Payout eligibility and accounting

- Status: Accepted
- Date: 2026-12-26

## Context

Every merchant has a payable account: a credit-normal liability that says what the platform owes
the merchant. A card capture credits it with the captured amount net of the platform fee; a wallet
capture credits it with the gross (`HOLD_CAPTURE`) and the platform fee debits it (`PAYMENT_FEE`);
a refund debits it. Payables may go negative (`allow_negative` is required by `LL090`), because a
refund or a later correction can claim back money already paid out.

A payout sends part of that balance to the merchant's bank. It must never pay a capture or refund
twice, must not pay card money before the processor has settled it, and must leave a ledger that
still explains every cent of the payable.

## Options

1. **Pay the payable balance.** Simple, but nothing records which captures a payout paid, so a
   returned payout cannot release exactly what it took, and a source can be paid twice by
   overlapping runs.
2. **Pay per settlement batch.** Ties payouts to the processor's net, which includes the processor
   fee: the merchant would bear an expense that is the platform's.
3. **Pay per source transaction.** Each capture, wallet fee and refund that moved the payable is an
   item; a payout is a set of items, and each item is in at most one active payout.

## Decision

Option 3.

- **Merchant amount.** An item's amount is exactly what its transaction moved on the merchant
  payable, credit positive: captures positive, wallet fees and refunds negative. It is derived from
  the posted entries, published by the payments module in `merchant_payable_movements_view`. It is
  not the processor gross and not the settlement net: processor fees are the platform's expense
  (`PROCESSOR_FEE_EXPENSE`, posted at settlement) and never touch the payable.
- **Eligibility.** A card item is payable once its transaction is in a `CLOSED` settlement batch
  (`settled_items_view`, published by the settlement module), whatever the batch's date. A wallet
  item is payable from the first business day on or after its effective day in the calendar's time
  zone plus the merchant's `wallet_hold_business_days`. The same rule is coded twice: in
  `PayoutEligibility` and in trigger `payout_items_guard`, which re-checks every item at insert
  through the views (`LL151`). Paying a card item before the processor's deposit is reconciled is an
  accepted business decision for now (risk R-51); reconciliation can revisit it.
- **One active payout per source.** The partial unique index `payout_items_one_active_per_source`
  holds one active item per source transaction. A canceled or returned payout deactivates its items
  in the same transaction as its reversal, so they are paid again by a later payout, once. Items are
  immutable except for that one change (`LL150`).
- **One payout per merchant and date.** A partial unique index allows one `CREATED`, `SUBMITTED`
  or `PAID` payout per merchant and payout date; assembly takes a per-merchant advisory transaction
  lock, so concurrent assemblies create one payout and the others find it.
- **Thresholds.** A payout is created only when its eligible items sum to more than zero and to at
  least the merchant's minimum (default: one major unit of the currency). Otherwise the items carry
  forward to the next payout date, counted by reason. A disabled merchant accrues and is never paid.
- **Accounting.** A new system role `PAYOUTS_IN_TRANSIT` (liability, credit-normal, never negative)
  exists per ledger and currency: the chart-of-accounts template creates it for new ledgers and
  migration `V27` adds it to existing ones. At creation one `PAYOUT` transaction debits the merchant
  payable and credits payouts in transit. A cancel before submission or a bank return posts one
  `PAYOUT_REVERSAL` that mirrors it. A payout marked `PAID` posts nothing: the cash leaving the bank
  account is confirmed by the bank statement, which reconciliation reads, so the amount stays in
  transit until then, as settlement keeps the processor's net in clearing. `PAYOUT` and
  `PAYOUT_REVERSAL` transactions cannot be reversed through the generic reversal API.
- **Database checks.** At commit, `check_payout` requires a payout's amount and item count to equal
  its items, its items to be all active or (once canceled or returned) all inactive, its posting and
  reversal to be the exact lines, its file to match its ledger, currency and date, and an event for
  every state it reached (`LL152`). `check_payout_transaction` rejects a `PAYOUT` or
  `PAYOUT_REVERSAL` transaction that no payout records (`LL153`).
- **Funding.** Merchant payables may be negative, so the posting engine's no-negative rule never
  rejects a payout. A payout must still be funded: assembly carries the items forward when the
  payable's available balance is below the amount, re-checks the balance after posting under the
  balance row lock and rolls back if it went negative (`INSUFFICIENT_MERCHANT_BALANCE`), and the
  deferred trigger `payouts_funded` rejects a commit that leaves the payable negative (`LL155`).
- **Lock order.** Assembly takes the merchant's advisory lock, then the posting engine's period gate
  and balance rows. A cancel, return or payment confirmation locks the payout row, then the posting
  engine's locks. The file job locks the date's `CREATED` payout rows; it takes no ledger lock.

## Consequences

- Every cent paid out is traceable to the transactions it paid, and a return re-pays exactly those.
- The merchant payable equation (INV-41) and the in-transit equation (INV-42) can be checked
  independently by the verifier.
- Refunds and wallet fees net against captures within a payout. A refund that becomes payable
  after its capture was paid is netted in the next payout. Making negative items payable
  immediately, so that money a refund will claim back is never paid out first, is proposed but not
  implemented.
- Payouts in transit grows until reconciliation confirms the cash.

## Revisit when

- Reconciliation can confirm processor deposits: card eligibility may then require the deposit.
- Reserves, instant payouts or negative-balance recovery are added.
