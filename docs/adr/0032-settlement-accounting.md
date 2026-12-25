# ADR-0032: Settlement accounting through clearing and processor fee expense

- Status: Accepted
- Date: 2026-12-25

## Context

At capture, a card payment debits the processor receivable with the captured amount and credits
the merchant payable; the platform fee moves from the merchant payable to fee revenue. A refund
reverses part of that: it credits the receivable. The receivable therefore says what the
processor owes the platform for captures and refunds that have not yet been settled.

When the processor settles, it pays the batch net of its own fee. The money reaches the bank
account later, and whether it arrives, and in what amount, is only known from the bank statement,
which reconciliation reads. Until then the platform knows what it expects to receive, not what it
has received.

Options considered for the settlement posting:

1. **Post bank cash at settlement.** Simple, but books cash the bank has not confirmed; a short or
   missing payout would leave the bank account wrong until corrected.
2. **One posting per settled item.** Mirrors the processor's report line by line, but multiplies
   journal rows by the item count with no information the item table does not already hold.
3. **One SETTLEMENT transaction per batch into a clearing account.** The receivable is relieved of
   the batch's gross, the processor's fee is expensed, and the expected net sits in settlement
   clearing until reconciliation moves it to bank cash.

## Decision

Option 3.

- **Accounts by system role.** `SETTLEMENT_CLEARING` (asset, debit-normal, may be negative) and
  `PROCESSOR_FEE_EXPENSE` (expense, debit-normal) are identified by `accounts.system_role`, unique
  per ledger and currency, like `FX_POSITION` and `FEE_REVENUE`. New ledgers get both in their
  default currency from the chart-of-accounts template; migration `V26` tags the existing template
  clearing accounts and adds a fee expense account to every existing ledger. A ledger settling in
  another currency creates the two accounts with `POST /v1/ledgers/{ledgerId}/accounts` and
  `systemRole`. Check constraints bind each role to its account type and normal balance.
- **One transaction per batch.** With G the batch's signed gross (captures positive, refunds
  negative), F its processor fee (never negative) and N = G - F:
  - processor receivable: credit G when G > 0, debit -G when G < 0;
  - settlement clearing: debit N when N > 0, credit -N when N < 0;
  - processor fee expense: debit F when F > 0;
  - lines with a zero amount are omitted, and a batch with G = F = 0 posts nothing
    (`settlement_transaction_id` stays NULL).
  Since -G + N + F = 0 for every sign combination, the lines balance whatever the signs; a batch
  whose refunds exceed its captures credits clearing (the platform owes the processor).
- **Posted through the posting engine.** `SettlementPostings` in `ledger.application` builds the
  lines (`SettlementLines`, pure domain) and records a `POSTED` transaction of kind `SETTLEMENT`,
  effective at close time, in the close step's transaction, after the batch row lock. The posting
  engine takes the period gate and the balance rows in the global lock order, so the settlement
  batch row joins that order just before the period gate.
- **Database checks.** At commit, `check_settlement_batch` requires a closed batch's totals to
  equal its items and, when it has a transaction, that transaction to be a `POSTED` `SETTLEMENT`
  of the ledger whose entries are exactly the lines above for the batch's totals (`LL143`).
  `check_settlement_transaction` requires every `SETTLEMENT` transaction to belong to exactly one
  closed batch (`LL144`). `SETTLEMENT` transactions cannot be reversed (`LL040`,
  `TRANSACTION_NOT_REVERSIBLE`): a wrong settlement is corrected by an adjustment once
  reconciliation shows what happened.
- **Receivable equation.** For each processor, receivable balance = sum of its posted capture
  amounts - sum of its succeeded refund amounts - sum of its closed batches' gross. The verifier
  checks it (INV-38) along with one settlement per source (INV-35), batch totals (INV-36) and the
  posting lines (INV-37).
- **No bank cash posting.** Moving clearing to bank cash belongs to reconciliation, when a bank
  statement line confirms the payout.

## Consequences

- The receivable is relieved exactly when the processor's obligation is fixed (batch close), and
  the processor's fee is expensed at the same moment.
- Settlement clearing holds the expected payouts of closed batches; its balance per processor is
  the input reconciliation will match against bank statement lines.
- A fee withheld on a refund is a policy per fee schedule (`NONE` by default, `CHARGE` to apply
  the same formula); a fee returned by the processor on a refund is not modelled.
- Platform fees (merchant side) and processor fees (platform side) stay in separate accounts:
  `FEE_REVENUE` and `PROCESSOR_FEE_EXPENSE`.

## Revisit when

- Reconciliation is built: add the clearing-to-bank-cash posting and the treatment of short,
  missing or unexpected payouts.
- A processor reports fees per item that differ from the schedule: record the reported fee and
  post the difference as a reconciliation adjustment.
